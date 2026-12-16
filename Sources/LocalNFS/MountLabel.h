// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <CoreFoundation/CoreFoundation.h>
#include <string.h>

// The last component supplies the macOS volume name. Reject invalid labels
// rather than splitting a UTF-8 sequence or introducing path components.
static int valid_display_label(const char *label) {
    size_t n = strnlen(label, 97);
    if (!n || n > 96 || label[0] == ' ' || label[n - 1] == ' ' ||
        !strcmp(label, ".") || !strcmp(label, "..") || strpbrk(label, "/:<>\\"))
        return 0;
    for (size_t i = 0; i < n; ++i) {
        unsigned char c = (unsigned char)label[i];
        if (c < 32 || c == 127) return 0;
    }
    CFStringRef decoded = CFStringCreateWithBytes(kCFAllocatorDefault, (const UInt8 *)label,
                                                  (CFIndex)n, kCFStringEncodingUTF8, false);
    if (!decoded) return 0;
    CFRelease(decoded);
    return 1;
}
