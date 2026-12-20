// Test-only counters and two synthetic monochrome page layouts.
// The caller owns two locked NV12 planes sized for 720p, 1080p or 1440p.
#pragma once
#include <libproc.h>
#include <mach/mach_time.h>
#include <stdint.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>

static inline int sample_usage(double *cpu_seconds, double *mib) {
    struct rusage_info_v4 usage;
    mach_timebase_info_data_t scale;
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&usage) ||
        mach_timebase_info(&scale) != KERN_SUCCESS) return 0;
    *cpu_seconds = (usage.ri_user_time + usage.ri_system_time) * (double)scale.numer / scale.denom / 1e9;
    *mib = usage.ri_phys_footprint / 1048576.0;
    return 1;
}

static inline uint32_t mix_row(uint32_t v) {
    v *= 2654435769u;
    return v ^ (v >> 13);
}

static inline void draw_table(int width, int height, uint8_t *luma, int pitch, uint8_t *chroma,
                              int uv_pitch, int frame, int shift, int graph) {
    int row_height = width >= 1920 ? 30 : 22;
    int margin = width / 6;
    int column = (width - margin) / 4;
    for (int y = 0; y < height; y++) {
        uint8_t *line = luma + y * pitch;
        if (y < height / 12) {
            memset(line, 225, width);
            continue;
        }
        if (graph) {
            // A dark chart radically changes the image without touching the frame marker.
            memset(line, 38, width);
            for (int bar = 1; bar < 24; bar++) {
                int size = width / 25;
                int top = height / 6 + (int)(mix_row(bar) % (height * 2 / 3));
                if (y >= top && y < height * 9 / 10) memset(line + bar * size, 157, size * 3 / 4);
            }
            continue;
        }
        int offset = (y + shift) % row_height;
        uint32_t seed = mix_row((y + shift) / row_height);
        memset(line, 52, margin);
        if (y % row_height < 7) memset(line + 24, 148, width / 12);
        memset(line + margin, offset == 0 ? 175 : 218 + (seed % 2) * 9, width - margin);
        if (offset < 5 || offset >= row_height - 7) continue;
        for (int j = 0; j < 4; j++) {
            int start = margin + j * column + 12;
            int cells = mix_row(seed + j) % ((column - 36) / 10) + 1;
            uint32_t pattern = (seed + j) * 65521u + 1;
            for (int x = start; x < start + cells * 10; x += 10) {
                pattern = mix_row(pattern);
                line[x] = line[x + 1] = line[x + 6] = 56;
                if ((pattern >> offset) & 1) memset(line + x + 2, 75, 4);
            }
        }
    }
    for (int y = 0; y < height / 2; y++) memset(chroma + y * uv_pitch, 128, width);
    // Only the synthetic frame counter is ever read back by the receiver.
    for (int bit = 0; bit < 16; bit++) {
        for (int y = height / 64; y < height / 24; y++) {
            memset(luma + pitch * y + bit * (width / 20), (frame >> bit) & 1 ? 235 : 16, width / 20);
        }
    }
}
