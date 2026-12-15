// Reader (and a small writer used by tests) for SQPAK01 containers produced by
// tools/pack_diesel_assets.py.
//
// Layout (little-endian): 32-byte header `<8sIIQQ>` = magic "SQPAK01\0", version (1),
// entry count, TOC offset, TOC size; payloads aligned to 64 bytes; UTF-8 JSON TOC at the end.
#ifndef DIESEL_SQPAK_ARCHIVE_H
#define DIESEL_SQPAK_ARCHIVE_H

#include <cstdint>
#include <cstdio>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "MiniJson.h"

namespace diesel {

struct SQPakEntry {
    std::string key;         // normalised lowercase logical path (media/script/main.nut)
    uint64_t offset = 0;
    uint64_t length = 0;
    std::string kind;        // script, image, audio, video, font, config, data
    std::string realFormat;  // webp, png, jpg, ogg, m4a, mp4, nut-bytecode, nut-text, otf, ttf, ini ...
    std::string sourcePath;  // original archive path (case preserved; .wmv for transcoded movies)
    int origW = 0, origH = 0;
    int cropX = 0, cropY = 0, cropW = 0, cropH = 0;
    bool trimmed = false;
    bool alias = false;
};

class SQPakArchive {
public:
    SQPakArchive();
    ~SQPakArchive();
    SQPakArchive(const SQPakArchive &) = delete;
    SQPakArchive &operator=(const SQPakArchive &) = delete;

    bool open(const std::string &path, std::string *error);
    bool openMemory(std::vector<uint8_t> bytes, std::string *error);

    const SQPakEntry *find(const std::string &path) const;
    bool read(const SQPakEntry &entry, std::vector<uint8_t> &out) const;
    /// Part of a payload: [offset, offset + length) relative to the entry, clamped to it.
    bool readRange(const SQPakEntry &entry, uint64_t offset, uint64_t length, std::vector<uint8_t> &out) const;
    bool readPath(const std::string &path, std::vector<uint8_t> &out) const;
    bool readText(const std::string &path, std::string &out) const;
    bool contains(const std::string &path) const { return find(path) != nullptr; }
    bool hasPrefix(const std::string &prefix) const;

    const std::vector<SQPakEntry> &entries() const { return entries_; }
    const Json &toc() const { return toc_; }
    const std::string &path() const { return path_; }
    uint64_t fileSize() const { return fileSize_; }

    /// Same normalisation as tools/pack_diesel_assets.py `normalize_key`: lowercase ASCII,
    /// forward slashes, no leading "./" or "/", "." and ".." resolved.
    static std::string normalize(const std::string &path);
    /// Checks the first 8 bytes of a file: true for "SQPAK01\0".
    static bool sniff(const uint8_t *bytes, size_t length);

private:
    bool parseToc(const char *data, size_t length, uint32_t expectedCount, std::string *error);

    std::string path_;
    FILE *file_ = nullptr;
    std::vector<uint8_t> memory_;
    bool inMemory_ = false;
    uint64_t fileSize_ = 0;
    std::vector<SQPakEntry> entries_;
    std::unordered_map<std::string, size_t> index_;
    Json toc_;
    mutable std::mutex lock_;
};

/// Builds SQPAK01 images in memory (tests, tooling).
class SQPakWriter {
public:
    void add(const std::string &key, const std::vector<uint8_t> &payload, const std::string &kind,
             const std::string &realFormat, int origW = 0, int origH = 0);
    void addText(const std::string &key, const std::string &text, const std::string &kind,
                 const std::string &realFormat);
    std::vector<uint8_t> finish() const;
    bool writeFile(const std::string &path) const;

private:
    struct Item {
        std::string key, kind, realFormat;
        std::vector<uint8_t> payload;
        int origW, origH;
    };
    std::vector<Item> items_;
};

}  // namespace diesel

#endif
