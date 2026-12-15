// DieselCore: native runtime for 2D visual novels scripted in Squirrel 2.2.4.
//
// Squirrel is built WITHOUT _SQ64 on every platform (iOS arm64 is LP64, Windows x64 is LLP64):
// SQInteger and SQFloat stay 32-bit so `0xFAFA RIQS` bytecode written by a 32-bit build loads
// unchanged, while pointers keep their native size. See ThirdParty/squirrel/DIESEL_PATCHES.md.
#ifndef DIESEL_CONFIG_H
#define DIESEL_CONFIG_H

#include <squirrel.h>
#include <cstdint>

#ifdef _SQ64
#error "DieselCore must be compiled without _SQ64 (32-bit SQInteger bytecode compatibility)"
#endif

static_assert(sizeof(SQInteger) == 4, "SQInteger must be 32-bit to read 32-bit Squirrel 2.2.4 bytecode");
static_assert(sizeof(SQUnsignedInteger) == 4, "SQUnsignedInteger must be 32-bit");
static_assert(sizeof(SQFloat) == 4, "SQFloat must be a 32-bit float");
static_assert(sizeof(SQChar) == 1, "SQChar must be char (no SQUNICODE)");
static_assert(sizeof(SQRawObjectVal) >= sizeof(void *), "raw object view must cover a native pointer");

namespace diesel {

constexpr int kDefaultScreenWidth = 1024;
constexpr int kDefaultScreenHeight = 576;
constexpr const char *kSQPakMagic = "SQPAK01";  // followed by one NUL byte (8 bytes total)
constexpr uint32_t kScrpMagic = 0x50524353u;   // "SCRP" little-endian
constexpr uint16_t kBytecodeTag = 0xFAFA;       // SQ_BYTECODE_STREAM_TAG

}  // namespace diesel

#endif
