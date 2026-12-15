#include "SettingIni.h"

#include <cstdlib>

#include "SQPakArchive.h"

namespace diesel {

std::string lowerAscii(const std::string &s) {
    std::string out = s;
    for (char &c : out) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return out;
}

std::string trimAscii(const std::string &s) {
    size_t b = 0, e = s.size();
    while (b < e && (s[b] == ' ' || s[b] == '\t' || s[b] == '\r' || s[b] == '\n')) ++b;
    while (e > b && (s[e - 1] == ' ' || s[e - 1] == '\t' || s[e - 1] == '\r' || s[e - 1] == '\n')) --e;
    return s.substr(b, e - b);
}

static std::string unquote(const std::string &v) {
    if (v.size() >= 2 && ((v.front() == '"' && v.back() == '"') || (v.front() == '\'' && v.back() == '\''))) {
        return v.substr(1, v.size() - 2);
    }
    return v;
}

bool IniFile::parse(const std::string &input) {
    entries_.clear();
    std::string text = input;
    if (text.size() >= 3 && static_cast<unsigned char>(text[0]) == 0xEF && static_cast<unsigned char>(text[1]) == 0xBB &&
        static_cast<unsigned char>(text[2]) == 0xBF) {
        text.erase(0, 3);
    }
    std::string current;
    size_t i = 0;
    while (i < text.size()) {
        size_t j = text.find('\n', i);
        if (j == std::string::npos) j = text.size();
        std::string line = trimAscii(text.substr(i, j - i));
        i = j + 1;
        if (line.empty() || line[0] == ';' || line[0] == '#' || (line.size() > 1 && line[0] == '/' && line[1] == '/')) continue;
        if (line[0] == '[') {
            size_t close = line.find(']');
            current = trimAscii(line.substr(1, close == std::string::npos ? std::string::npos : close - 1));
            continue;
        }
        size_t eq = line.find('=');
        if (eq == std::string::npos) continue;
        std::string key = trimAscii(line.substr(0, eq));
        std::string value = trimAscii(line.substr(eq + 1));
        // Strip a trailing ; comment outside quotes.
        if (!value.empty() && value[0] != '"' && value[0] != '\'') {
            size_t sc = value.find(';');
            if (sc != std::string::npos) value = trimAscii(value.substr(0, sc));
        }
        entries_.push_back(Entry{current, key, unquote(value)});
    }
    return true;
}

std::string IniFile::get(const std::string &section, const std::string &key, const std::string &def) const {
    std::string s = lowerAscii(section), k = lowerAscii(key);
    for (auto it = entries_.rbegin(); it != entries_.rend(); ++it) {
        if (lowerAscii(it->section) == s && lowerAscii(it->key) == k) return it->value;
    }
    return def;
}

int IniFile::getInt(const std::string &section, const std::string &key, int def) const {
    std::string v = get(section, key);
    if (v.empty()) return def;
    char *end = nullptr;
    long n = std::strtol(v.c_str(), &end, 0);
    if (end == v.c_str()) return def;
    return static_cast<int>(n);
}

std::vector<std::pair<std::string, std::string>> IniFile::section(const std::string &name) const {
    std::vector<std::pair<std::string, std::string>> out;
    std::string s = lowerAscii(name);
    for (const auto &e : entries_) {
        if (lowerAscii(e.section) == s) out.emplace_back(e.key, e.value);
    }
    return out;
}

bool DieselSettings::load(const std::string &text) {
    ini.parse(text);
    screenWidth = ini.getInt("Init", "SCREEN_WIDTH", 1024);
    screenHeight = ini.getInt("Init", "SCREEN_HEIGHT", 576);
    if (screenWidth <= 0 || screenWidth > 8192) screenWidth = 1024;
    if (screenHeight <= 0 || screenHeight > 8192) screenHeight = 576;
    windowName = ini.get("Init", "WINDOW_NAME");
    codePage = ini.getInt("Init", "CODE_PAGE", 65001);
    version = ini.get("App", "VERSION");
    savePath = ini.get("App", "SAVE_PATH");
    fonts.clear();
    for (const auto &kv : ini.section("Font")) {
        std::string path = kv.second;
        size_t bar = path.find('|');
        if (bar != std::string::npos) path = path.substr(0, bar);
        fonts[kv.first] = SQPakArchive::normalize(path);
    }
    return true;
}

}  // namespace diesel
