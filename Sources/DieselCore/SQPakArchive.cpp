#include "SQPakArchive.h"

#include <cstring>

namespace diesel {

namespace {

uint32_t readU32(const uint8_t *p) {
    return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) | (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

uint64_t readU64(const uint8_t *p) {
    return static_cast<uint64_t>(readU32(p)) | (static_cast<uint64_t>(readU32(p + 4)) << 32);
}

void putU32(std::vector<uint8_t> &out, size_t at, uint32_t v) {
    for (int i = 0; i < 4; ++i) out[at + i] = static_cast<uint8_t>(v >> (8 * i));
}

void putU64(std::vector<uint8_t> &out, size_t at, uint64_t v) {
    for (int i = 0; i < 8; ++i) out[at + i] = static_cast<uint8_t>(v >> (8 * i));
}

bool seekFile(FILE *f, uint64_t offset) {
#if defined(_WIN32)
    return _fseeki64(f, static_cast<long long>(offset), SEEK_SET) == 0;
#else
    return fseeko(f, static_cast<off_t>(offset), SEEK_SET) == 0;
#endif
}

uint64_t tellFileSize(FILE *f) {
#if defined(_WIN32)
    if (_fseeki64(f, 0, SEEK_END) != 0) return 0;
    long long n = _ftelli64(f);
#else
    if (fseeko(f, 0, SEEK_END) != 0) return 0;
    off_t n = ftello(f);
#endif
    return n < 0 ? 0 : static_cast<uint64_t>(n);
}

constexpr size_t kHeaderSize = 32;
constexpr uint32_t kVersion = 1;

}  // namespace

SQPakArchive::SQPakArchive() = default;

SQPakArchive::~SQPakArchive() {
    if (file_) std::fclose(file_);
}

bool SQPakArchive::sniff(const uint8_t *bytes, size_t length) {
    return length >= 8 && std::memcmp(bytes, "SQPAK01\0", 8) == 0;
}

std::string SQPakArchive::normalize(const std::string &path) {
    std::string p;
    p.reserve(path.size());
    for (char c : path) {
        if (c == '\\') c = '/';
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
        p.push_back(c);
    }
    // trim ASCII whitespace
    size_t b = 0, e = p.size();
    while (b < e && (p[b] == ' ' || p[b] == '\t' || p[b] == '\r' || p[b] == '\n')) ++b;
    while (e > b && (p[e - 1] == ' ' || p[e - 1] == '\t' || p[e - 1] == '\r' || p[e - 1] == '\n')) --e;
    p = p.substr(b, e - b);
    std::vector<std::string> parts;
    size_t i = 0;
    while (i <= p.size()) {
        size_t j = p.find('/', i);
        if (j == std::string::npos) j = p.size();
        std::string comp = p.substr(i, j - i);
        if (comp.empty() || comp == ".") {
            // skip
        } else if (comp == "..") {
            if (!parts.empty()) parts.pop_back();
        } else {
            parts.push_back(comp);
        }
        i = j + 1;
    }
    std::string out;
    for (size_t k = 0; k < parts.size(); ++k) {
        if (k) out.push_back('/');
        out += parts[k];
    }
    return out;
}

bool SQPakArchive::open(const std::string &path, std::string *error) {
    std::lock_guard<std::mutex> guard(lock_);
    path_ = path;
    file_ = std::fopen(path.c_str(), "rb");
    if (!file_) {
        if (error) *error = "cannot open " + path;
        return false;
    }
    fileSize_ = tellFileSize(file_);
    uint8_t header[kHeaderSize];
    if (!seekFile(file_, 0) || std::fread(header, 1, kHeaderSize, file_) != kHeaderSize) {
        if (error) *error = "file too small for a SQPAK01 header";
        return false;
    }
    if (!sniff(header, kHeaderSize)) {
        if (error) *error = "not a SQPAK01 container";
        return false;
    }
    uint32_t version = readU32(header + 8);
    uint32_t count = readU32(header + 12);
    uint64_t tocOffset = readU64(header + 16);
    uint64_t tocSize = readU64(header + 24);
    if (version != kVersion) {
        if (error) *error = "unsupported SQPAK01 version " + std::to_string(version);
        return false;
    }
    if (tocOffset < kHeaderSize || tocOffset + tocSize > fileSize_ || tocSize > (512ull << 20)) {
        if (error) *error = "TOC range outside the file";
        return false;
    }
    std::vector<char> toc(static_cast<size_t>(tocSize));
    if (!seekFile(file_, tocOffset) || std::fread(toc.data(), 1, toc.size(), file_) != toc.size()) {
        if (error) *error = "cannot read TOC";
        return false;
    }
    return parseToc(toc.data(), toc.size(), count, error);
}

bool SQPakArchive::openMemory(std::vector<uint8_t> bytes, std::string *error) {
    std::lock_guard<std::mutex> guard(lock_);
    memory_ = std::move(bytes);
    inMemory_ = true;
    fileSize_ = memory_.size();
    path_ = "<memory>";
    if (memory_.size() < kHeaderSize || !sniff(memory_.data(), memory_.size())) {
        if (error) *error = "not a SQPAK01 container";
        return false;
    }
    uint32_t version = readU32(memory_.data() + 8);
    uint32_t count = readU32(memory_.data() + 12);
    uint64_t tocOffset = readU64(memory_.data() + 16);
    uint64_t tocSize = readU64(memory_.data() + 24);
    if (version != kVersion || tocOffset < kHeaderSize || tocOffset + tocSize > fileSize_) {
        if (error) *error = "invalid SQPAK01 header";
        return false;
    }
    return parseToc(reinterpret_cast<const char *>(memory_.data()) + tocOffset, static_cast<size_t>(tocSize), count,
                    error);
}

bool SQPakArchive::parseToc(const char *data, size_t length, uint32_t expectedCount, std::string *error) {
    if (!Json::parse(data, length, toc_, error)) return false;
    const Json &list = toc_.get("entries");
    if (!list.isArray()) {
        if (error) *error = "TOC has no entries array";
        return false;
    }
    entries_.clear();
    index_.clear();
    entries_.reserve(list.size());
    for (size_t i = 0; i < list.size(); ++i) {
        const Json &j = list.at(i);
        SQPakEntry e;
        e.key = normalize(j.get("key").asString());
        e.offset = static_cast<uint64_t>(j.get("offset").asInt());
        e.length = static_cast<uint64_t>(j.get("length").asInt());
        e.kind = j.get("kind").asString();
        e.realFormat = j.get("realFormat").asString();
        e.sourcePath = j.get("sourcePath").asString();
        e.origW = static_cast<int>(j.get("origW").asInt());
        e.origH = static_cast<int>(j.get("origH").asInt());
        e.cropX = static_cast<int>(j.get("cropX").asInt());
        e.cropY = static_cast<int>(j.get("cropY").asInt());
        e.cropW = static_cast<int>(j.get("cropW").asInt(e.origW));
        e.cropH = static_cast<int>(j.get("cropH").asInt(e.origH));
        e.trimmed = j.get("trimmed").asBool();
        e.alias = j.get("alias").asBool();
        if (e.key.empty()) continue;
        if (e.offset + e.length > fileSize_ || (e.length && e.offset < kHeaderSize)) {
            if (error) *error = "entry outside the file: " + e.key;
            return false;
        }
        index_[e.key] = entries_.size();
        entries_.push_back(std::move(e));
    }
    if (expectedCount && expectedCount != entries_.size()) {
        if (error) *error = "TOC entry count does not match the header";
        return false;
    }
    return true;
}

const SQPakEntry *SQPakArchive::find(const std::string &path) const {
    auto it = index_.find(normalize(path));
    return it == index_.end() ? nullptr : &entries_[it->second];
}

bool SQPakArchive::hasPrefix(const std::string &prefix) const {
    std::string p = normalize(prefix);
    if (p.empty()) return !entries_.empty();
    if (index_.count(p)) return true;
    p.push_back('/');
    for (const auto &e : entries_) {
        if (e.key.compare(0, p.size(), p) == 0) return true;
    }
    return false;
}

bool SQPakArchive::read(const SQPakEntry &entry, std::vector<uint8_t> &out) const {
    out.resize(static_cast<size_t>(entry.length));
    if (entry.length == 0) return true;
    std::lock_guard<std::mutex> guard(lock_);
    if (inMemory_) {
        std::memcpy(out.data(), memory_.data() + entry.offset, out.size());
        return true;
    }
    if (!file_ || !seekFile(file_, entry.offset)) return false;
    return std::fread(out.data(), 1, out.size(), file_) == out.size();
}

bool SQPakArchive::readRange(const SQPakEntry &entry, uint64_t offset, uint64_t length, std::vector<uint8_t> &out) const {
    if (offset > entry.length) offset = entry.length;
    if (length > entry.length - offset) length = entry.length - offset;
    out.resize(static_cast<size_t>(length));
    if (length == 0) return true;
    std::lock_guard<std::mutex> guard(lock_);
    if (inMemory_) {
        std::memcpy(out.data(), memory_.data() + entry.offset + offset, out.size());
        return true;
    }
    if (!file_ || !seekFile(file_, entry.offset + offset)) return false;
    return std::fread(out.data(), 1, out.size(), file_) == out.size();
}

bool SQPakArchive::readPath(const std::string &path, std::vector<uint8_t> &out) const {
    const SQPakEntry *e = find(path);
    return e && read(*e, out);
}

bool SQPakArchive::readText(const std::string &path, std::string &out) const {
    std::vector<uint8_t> bytes;
    if (!readPath(path, bytes)) return false;
    out.assign(bytes.begin(), bytes.end());
    return true;
}

void SQPakWriter::add(const std::string &key, const std::vector<uint8_t> &payload, const std::string &kind,
                      const std::string &realFormat, int origW, int origH) {
    items_.push_back(Item{SQPakArchive::normalize(key), kind, realFormat, payload, origW, origH});
}

void SQPakWriter::addText(const std::string &key, const std::string &text, const std::string &kind,
                          const std::string &realFormat) {
    add(key, std::vector<uint8_t>(text.begin(), text.end()), kind, realFormat);
}

std::vector<uint8_t> SQPakWriter::finish() const {
    std::vector<uint8_t> out(kHeaderSize, 0);
    Json toc = Json::makeObject();
    toc.set("format", Json::makeString("SQPAK01"));
    toc.set("version", Json::makeNumber(1));
    Json list = Json::makeArray();
    for (const auto &item : items_) {
        while (out.size() % 64) out.push_back(0);
        Json e = Json::makeObject();
        e.set("key", Json::makeString(item.key));
        e.set("offset", Json::makeNumber(static_cast<double>(out.size())));
        e.set("length", Json::makeNumber(static_cast<double>(item.payload.size())));
        e.set("kind", Json::makeString(item.kind));
        e.set("realFormat", Json::makeString(item.realFormat));
        if (item.origW > 0 && item.origH > 0) {
            e.set("origW", Json::makeNumber(item.origW));
            e.set("origH", Json::makeNumber(item.origH));
            e.set("cropX", Json::makeNumber(0));
            e.set("cropY", Json::makeNumber(0));
            e.set("cropW", Json::makeNumber(item.origW));
            e.set("cropH", Json::makeNumber(item.origH));
        }
        list.push(e);
        out.insert(out.end(), item.payload.begin(), item.payload.end());
    }
    toc.set("entries", list);
    while (out.size() % 64) out.push_back(0);
    std::string text = toc.dump();
    uint64_t tocOffset = out.size();
    out.insert(out.end(), text.begin(), text.end());
    std::memcpy(out.data(), "SQPAK01\0", 8);
    putU32(out, 8, kVersion);
    putU32(out, 12, static_cast<uint32_t>(items_.size()));
    putU64(out, 16, tocOffset);
    putU64(out, 24, text.size());
    return out;
}

bool SQPakWriter::writeFile(const std::string &path) const {
    std::vector<uint8_t> bytes = finish();
    FILE *f = std::fopen(path.c_str(), "wb");
    if (!f) return false;
    bool ok = std::fwrite(bytes.data(), 1, bytes.size(), f) == bytes.size();
    std::fclose(f);
    return ok;
}

}  // namespace diesel
