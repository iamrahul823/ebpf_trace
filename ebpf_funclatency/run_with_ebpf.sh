#!/bin/bash
#
# RUN EXISTING BENCHMARK WITH eBPF KERNEL TRACING
# ================================================
# 
# This script integrates eBPF tracing with your EXISTING experiment.py flow.
# It does NOT create new TLS connections - it traces YOUR project's benchmark.
#
# What it does:
#   1. Starts eBPF kernel tracing (tcp_*, netem_*, etc.)
#   2. Calls experiment.py with your parameters (uses your existing measurement flow)
#   3. Stops eBPF and saves results
#   4. Analyzes energy + eBPF data correlation
#
# Usage: 
#   sudo ./run_with_ebpf.sh <kem> <sig> <delay_ms> <runs> [measurement_time]
#
# Examples:
#   sudo ./run_with_ebpf.sh x25519 rsa 0 5 60      # 0ms delay, 5 runs, 60s each
#   sudo ./run_with_ebpf.sh x25519 rsa 1 5 60      # 1ms delay  
#   sudo ./run_with_ebpf.sh x25519 rsa 5 5 60      # 5ms delay
#

set -e

# Parse arguments
KEM_ALG="${1:-x25519}"
SIG_ALG="${2:-rsa}"
DELAY_MS="${3:-0}"
NUM_RUNS="${4:-5}"
MEASUREMENT_TIME="${5:-60}"

TIMESTAMP=$(date +%Y%m%d_%H%M%S)

# Directories
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CODE_DIR="$(dirname "$SCRIPT_DIR")"
BASE_DIR="$(dirname "$CODE_DIR")"
OUTPUT_DIR="${BASE_DIR}/ebpf_${KEM_ALG}_${DELAY_MS}ms_${TIMESTAMP}"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

echo -e "${CYAN}"
echo "╔═══════════════════════════════════════════════════════════════════════╗"
echo "║     BENCHMARK WITH eBPF TRACING (Using experiment.py)                 ║"
echo "╚═══════════════════════════════════════════════════════════════════════╝"
echo -e "${NC}"

echo -e "${YELLOW}Configuration:${NC}"
echo "  KEM Algorithm:     $KEM_ALG"
echo "  SIG Algorithm:     $SIG_ALG"
echo "  Network Delay:     ${DELAY_MS}ms"
echo "  Runs:              $NUM_RUNS"
echo "  Measurement Time:  ${MEASUREMENT_TIME}s per run"
echo "  Output:            $OUTPUT_DIR"
echo ""

# Check requirements
if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}ERROR: Must run as root (for eBPF)${NC}"
    echo "Usage: sudo $0 <kem> <sig> <delay_ms> [runs] [measurement_time]"
    exit 1
fi

if ! command -v bpftrace &> /dev/null; then
    echo -e "${RED}ERROR: bpftrace not installed${NC}"
    exit 1
fi

# Create output directory
mkdir -p "$OUTPUT_DIR"
chmod 777 "$OUTPUT_DIR"

# TC config for experiment.py
if [[ "$DELAY_MS" -eq 0 ]]; then
    TC_CONFIG=""
else
    TC_CONFIG="delay ${DELAY_MS}ms"
fi

# Summary CSV
SUMMARY_FILE="$OUTPUT_DIR/summary.csv"
echo "run,connections,energy_total_uJ,energy_per_conn_uJ,time_per_conn_us,tcp_sendmsg_count,tcp_sendmsg_total_ns,tcp_recvmsg_count,tcp_recvmsg_total_ns,tcp_connect_count,tcp_close_count,netem_enqueue_count,netem_dequeue_count,schedule_count" > "$SUMMARY_FILE"

echo -e "${CYAN}═══════════════════════════════════════════════════════════════════════${NC}"
echo -e "${CYAN}Starting eBPF tracing + ${NUM_RUNS} benchmark runs${NC}"
echo -e "${CYAN}═══════════════════════════════════════════════════════════════════════${NC}"

# Step 1: Start eBPF tracing (runs for entire experiment duration)
EBPF_OUTPUT="$OUTPUT_DIR/ebpf_trace.txt"
echo -e "${YELLOW}[Step 1] Starting eBPF kernel tracing...${NC}"
bpftrace "$SCRIPT_DIR/tls_kernel_trace.bt" > "$EBPF_OUTPUT" 2>&1 &
EBPF_PID=$!
sleep 3

if ! kill -0 $EBPF_PID 2>/dev/null; then
    echo -e "${RED}ERROR: eBPF tracing failed to start${NC}"
    exit 1
fi
echo "  eBPF PID: $EBPF_PID (will trace all runs)"

# Step 2: Run experiment.py with your existing infrastructure
echo -e "${YELLOW}[Step 2] Running experiment.py (${NUM_RUNS} runs × ${MEASUREMENT_TIME}s each)...${NC}"

cd "$CODE_DIR"

# Create output directory for experiment.py (must be NEW directory)
EXPERIMENT_OUT="$OUTPUT_DIR/exp_results_${TIMESTAMP}"
mkdir -p "$OUTPUT_DIR"
chmod 777 "$OUTPUT_DIR"

# Run experiment.py single command with your existing benchmark infrastructure
# Set MEASUREMENT_TIME as env variable (used by run_single_experiment.sh)
export MEASUREMENT_TIME="$MEASUREMENT_TIME"

if [[ -z "$TC_CONFIG" ]]; then
    python3 experiment.py single \
        --kem "$KEM_ALG" \
        --sig "$SIG_ALG" \
        --runs "$NUM_RUNS" \
        --output-dir "$EXPERIMENT_OUT" \
        2>&1 | tee "$OUTPUT_DIR/experiment.log"
else
    python3 experiment.py single \
        --kem "$KEM_ALG" \
        --sig "$SIG_ALG" \
        --runs "$NUM_RUNS" \
        --tc "$TC_CONFIG" \
        --output-dir "$EXPERIMENT_OUT" \
        2>&1 | tee "$OUTPUT_DIR/experiment.log"
fi

EXPERIMENT_EXIT=$?

# Step 3: Stop eBPF tracing
echo -e "${YELLOW}[Step 3] Stopping eBPF tracing...${NC}"
kill -INT $EBPF_PID 2>/dev/null || true
wait $EBPF_PID 2>/dev/null || true
sleep 2
echo "  eBPF trace saved to: $EBPF_OUTPUT"

# Step 4: Parse results from experiment output
echo -e "${YELLOW}[Step 4] Parsing results...${NC}"

# Results are in EXPERIMENT_OUT directory
LATEST_RESULTS="$EXPERIMENT_OUT"

echo "  Results directory: $LATEST_RESULTS"

# Parse benchmark results for each run
for ((run=0; run<NUM_RUNS; run++)); do
    RUN_NUM=$(printf "%03d" $run)
    
    # Find client stdout file
    STDOUT_FILE=$(find "$LATEST_RESULTS" -name "opensslclient_run${RUN_NUM}.stdout" 2>/dev/null | head -1)
    
    CONNECTIONS=0
    ENERGY_TOTAL=0
    ENERGY_PER_CONN=0
    TIME_PER_CONN=0
    
    if [[ -f "$STDOUT_FILE" ]]; then
        # Extract connections
        CONNECTIONS=$(grep -oP 'Measured connections:\s*\K\d+' "$STDOUT_FILE" 2>/dev/null | head -1 || echo "0")
        
        # Extract energy
        ENERGY_LINE=$(grep "^Energy:" "$STDOUT_FILE" 2>/dev/null | tail -1 || echo "")
        ENERGY_TOTAL=$(echo "$ENERGY_LINE" | grep -oP '\d+(?= uJ total)' || echo "0")
        ENERGY_PER_CONN=$(echo "$ENERGY_LINE" | grep -oP '\d+(?= uJ per connection)' || echo "0")
        
        # Extract time
        TIME_LINE=$(grep "RDTSC-CPU-CYCLES:" "$STDOUT_FILE" 2>/dev/null | head -1 || echo "")
        TIME_PER_CONN=$(echo "$TIME_LINE" | grep -oP '≈[\d.]+(?=μs)' | tr -d '≈' || echo "0")
        
        echo "  Run $run: $CONNECTIONS connections, $ENERGY_PER_CONN μJ/conn, ${TIME_PER_CONN}μs/conn"
    else
        echo "  Run $run: stdout file not found"
    fi
    
    #  (eBPF is aggregate, not per-run)
    echo "$run,$CONNECTIONS,$ENERGY_TOTAL,$ENERGY_PER_CONN,$TIME_PER_CONN,0,0,0,0,0,0,0,0,0" >> "$SUMMARY_FILE"
done

# Step 5: Parse eBPF aggregate data
echo -e "${YELLOW}[Step 5] Parsing eBPF trace data...${NC}"

if [[ -f "$EBPF_OUTPUT" ]]; then
    TCP_SEND_COUNT=$(grep "^tcp_sendmsg_count:" "$EBPF_OUTPUT" 2>/dev/null | awk '{print $2}' || echo "0")
    TCP_SEND_TOTAL=$(grep "^tcp_sendmsg_total_ns:" "$EBPF_OUTPUT" 2>/dev/null | awk '{print $2}' || echo "0")
    TCP_RECV_COUNT=$(grep "^tcp_recvmsg_count:" "$EBPF_OUTPUT" 2>/dev/null | awk '{print $2}' || echo "0")
    TCP_RECV_TOTAL=$(grep "^tcp_recvmsg_total_ns:" "$EBPF_OUTPUT" 2>/dev/null | awk '{print $2}' || echo "0")
    TCP_CONNECT=$(grep "^tcp_connect_count:" "$EBPF_OUTPUT" 2>/dev/null | awk '{print $2}' || echo "0")
    TCP_CLOSE=$(grep "^tcp_close_count:" "$EBPF_OUTPUT" 2>/dev/null | awk '{print $2}' || echo "0")
    NETEM_ENQ=$(grep "^netem_enqueue_count:" "$EBPF_OUTPUT" 2>/dev/null | awk '{print $2}' || echo "0")
    NETEM_DEQ=$(grep "^netem_dequeue_count:" "$EBPF_OUTPUT" 2>/dev/null | awk '{print $2}' || echo "0")
    DURATION=$(grep "^duration_seconds:" "$EBPF_OUTPUT" 2>/dev/null | awk '{print $2}' || echo "0")
    
    echo ""
    echo "  eBPF Summary (aggregate for all $NUM_RUNS runs):"
    echo "  ├── tcp_sendmsg:    $TCP_SEND_COUNT calls, total ${TCP_SEND_TOTAL}ns"
    echo "  ├── tcp_recvmsg:    $TCP_RECV_COUNT calls, total ${TCP_RECV_TOTAL}ns"
    echo "  ├── tcp_connect:    $TCP_CONNECT connections"
    echo "  ├── tcp_close:      $TCP_CLOSE connections"
    echo "  ├── netem_enqueue:  $NETEM_ENQ packets"
    echo "  ├── netem_dequeue:  $NETEM_DEQ packets"
    echo "  └── duration:       ${DURATION}s"
    
    # Add eBPF aggregate row
    echo "EBPF_AGGREGATE,0,0,0,0,$TCP_SEND_COUNT,$TCP_SEND_TOTAL,$TCP_RECV_COUNT,$TCP_RECV_TOTAL,$TCP_CONNECT,$TCP_CLOSE,$NETEM_ENQ,$NETEM_DEQ,0" >> "$SUMMARY_FILE"
fi

# Final summary
echo -e "${GREEN}"
echo "╔═══════════════════════════════════════════════════════════════════════╗"
echo "║                    BENCHMARK COMPLETE                                 ║"
echo "╚═══════════════════════════════════════════════════════════════════════╝"
echo -e "${NC}"

echo "Output directory: $OUTPUT_DIR"
echo ""
echo "Files:"
ls -la "$OUTPUT_DIR/"
echo ""
echo "Summary:"
cat "$SUMMARY_FILE"
echo ""

# Calculate averages
if command -v python3 &> /dev/null; then
    python3 << PYTHON_EOF
import csv
import sys

with open('$SUMMARY_FILE', 'r') as f:
    reader = csv.DictReader(f)
    rows = [r for r in reader if r['run'] != 'EBPF_AGGREGATE']

if rows:
    conns = [int(r['connections']) for r in rows if int(r['connections']) > 0]
    energies = [int(r['energy_per_conn_uJ']) for r in rows if int(r['energy_per_conn_uJ']) > 0]
    times = [float(r['time_per_conn_us']) for r in rows if float(r['time_per_conn_us'] or 0) > 0]
    
    if conns and energies:
        avg_conn = sum(conns) / len(conns)
        avg_energy = sum(energies) / len(energies)
        avg_time = sum(times) / len(times) if times else 0
        
        print(f"\\n{'='*60}")
        print(f"SUMMARY (${DELAY_MS}ms delay, {len(rows)} runs):")
        print(f"{'='*60}")
        print(f"  Avg Connections:    {avg_conn:.1f}")
        print(f"  Avg Energy/conn:    {avg_energy:.0f} μJ")
        print(f"  Avg Time/conn:      {avg_time:.1f} μs ({avg_time/1000:.2f} ms)")
        
        if avg_time > 0:
            power = avg_energy / avg_time
            print(f"  Estimated Power:    {power:.1f} W")
        print(f"{'='*60}")
PYTHON_EOF
fi

echo ""
echo -e "${GREEN}Done! Results saved to: $OUTPUT_DIR${NC}"
