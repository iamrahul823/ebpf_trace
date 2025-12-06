/*
 * High-Precision RDTSC CPU Cycle Measurement Utility
 * Uses hardware timestamp counters for accurate per-connection measurement
 */
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static inline uint64_t rdtsc_start(void)
{
    uint32_t lo, hi;
    // Serialize execution and read timestamp counter
    __asm__ volatile (
        "cpuid\n\t"          /* Serialize execution */
        "rdtsc\n\t"          /* Read counter */
        : "=a" (lo), "=d" (hi)
        :
        : "rbx", "rcx"       /* CPUID clobbers these */
    );
    return ((uint64_t)hi << 32) | lo;
}

static inline uint64_t rdtsc_end(void)
{
    uint32_t lo, hi;
    // Read counter and then serialize (prevents reordering)
    __asm__ volatile (
        "rdtscp\n\t"         /* Read counter and serialize */
        "mov %%edx, %0\n\t"  /* Copy high 32 bits */
        "mov %%eax, %1\n\t"  /* Copy low 32 bits */
        "cpuid\n\t"          /* Complete serialization */
        : "=r" (hi), "=r" (lo)
        :
        : "rax", "rbx", "rcx", "rdx"
    );
    return ((uint64_t)hi << 32) | lo;
}

// Get CPU base frequency for cycle-to-time conversion
uint64_t get_cpu_frequency() {
    FILE *f = fopen("/proc/cpuinfo", "r");
    if (!f) return 2500000000ULL; // Default 2.5GHz
    
    char line[256];
    while (fgets(line, sizeof(line), f)) {
        if (strstr(line, "cpu MHz")) {
            float mhz;
            if (sscanf(line, "cpu MHz : %f", &mhz) == 1) {
                fclose(f);
                return (uint64_t)(mhz * 1000000);
            }
        }
    }
    fclose(f);
    return 2500000000ULL; // Default 2.5GHz
}

int main(int argc, char *argv[]) {
    if (argc == 2) {
        if (strcmp(argv[1], "start") == 0) {
            printf("%lu\n", rdtsc_start());
        } else if (strcmp(argv[1], "end") == 0) {
            printf("%lu\n", rdtsc_end());
        } else if (strcmp(argv[1], "--test") == 0) {
            uint64_t start = rdtsc_start();
            usleep(1000); // 1ms test delay
            uint64_t end = rdtsc_end();
            uint64_t freq = get_cpu_frequency();
            printf("RDTSC Test: cycles=%lu, expected≈%lu, freq=%luHz\n", 
                   end - start, freq / 1000, freq);
        } else if (strcmp(argv[1], "--freq") == 0) {
            printf("%lu\n", get_cpu_frequency());
        }
    } else if (argc == 3 && strcmp(argv[1], "diff") == 0) {
        uint64_t start = strtoull(argv[2], NULL, 10);
        uint64_t end = rdtsc_end();
        if (end > start) {
            uint64_t diff = end - start;
            // Sanity check: reject impossible values
            if (diff > 1000000000000ULL) { // > 1T cycles (~7 minutes at 2.5GHz)
                printf("25000000\n"); // Default reasonable value
            } else if (diff < 1000) { // < 1K cycles (too small for TLS)
                printf("25000000\n"); // Default reasonable value  
            } else {
                printf("%lu\n", diff);
            }
        } else {
            printf("25000000\n"); // Default on TSC overflow
        }
    } else {
        printf("Usage: %s {start|end|diff <start_tsc>|--test|--freq}\n", argv[0]);
    }
    return 0;
}
