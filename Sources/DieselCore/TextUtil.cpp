#include "TextUtil.h"

#include "SettingIni.h"

namespace diesel {

std::vector<uint32_t> utf8Decode(const std::string &s) {
    std::vector<uint32_t> out;
    out.reserve(s.size());
    size_t i = 0, n = s.size();
    while (i < n) {
        unsigned char c = static_cast<unsigned char>(s[i]);
        uint32_t cp = 0xFFFD;
        size_t len = 1;
        if (c < 0x80) {
            cp = c;
        } else if ((c & 0xE0) == 0xC0 && i + 1 < n && (static_cast<unsigned char>(s[i + 1]) & 0xC0) == 0x80) {
            cp = ((c & 0x1Fu) << 6) | (static_cast<unsigned char>(s[i + 1]) & 0x3Fu);
            len = 2;
            if (cp < 0x80) cp = 0xFFFD;
        } else if ((c & 0xF0) == 0xE0 && i + 2 < n && (static_cast<unsigned char>(s[i + 1]) & 0xC0) == 0x80 &&
                   (static_cast<unsigned char>(s[i + 2]) & 0xC0) == 0x80) {
            cp = ((c & 0x0Fu) << 12) | ((static_cast<unsigned char>(s[i + 1]) & 0x3Fu) << 6) |
                 (static_cast<unsigned char>(s[i + 2]) & 0x3Fu);
            len = 3;
            if (cp < 0x800) cp = 0xFFFD;
        } else if ((c & 0xF8) == 0xF0 && i + 3 < n && (static_cast<unsigned char>(s[i + 1]) & 0xC0) == 0x80 &&
                   (static_cast<unsigned char>(s[i + 2]) & 0xC0) == 0x80 &&
                   (static_cast<unsigned char>(s[i + 3]) & 0xC0) == 0x80) {
            cp = ((c & 0x07u) << 18) | ((static_cast<unsigned char>(s[i + 1]) & 0x3Fu) << 12) |
                 ((static_cast<unsigned char>(s[i + 2]) & 0x3Fu) << 6) | (static_cast<unsigned char>(s[i + 3]) & 0x3Fu);
            len = 4;
            if (cp < 0x10000 || cp > 0x10FFFF) cp = 0xFFFD;
        }
        out.push_back(cp);
        i += len;
    }
    return out;
}

std::string utf8Encode(uint32_t cp) {
    std::string s;
    if (cp < 0x80) {
        s.push_back(static_cast<char>(cp));
    } else if (cp < 0x800) {
        s.push_back(static_cast<char>(0xC0 | (cp >> 6)));
        s.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp < 0x10000) {
        s.push_back(static_cast<char>(0xE0 | (cp >> 12)));
        s.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        s.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else {
        s.push_back(static_cast<char>(0xF0 | (cp >> 18)));
        s.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
        s.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        s.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
    return s;
}

std::string utf8Encode(const std::vector<uint32_t> &cps) {
    std::string s;
    for (uint32_t cp : cps) s += utf8Encode(cp);
    return s;
}

std::vector<uint16_t> utf8ToUtf16(const std::string &s) {
    std::vector<uint16_t> out;
    for (uint32_t cp : utf8Decode(s)) {
        if (cp >= 0x10000) {
            cp -= 0x10000;
            out.push_back(static_cast<uint16_t>(0xD800 + (cp >> 10)));
            out.push_back(static_cast<uint16_t>(0xDC00 + (cp & 0x3FF)));
        } else {
            out.push_back(static_cast<uint16_t>(cp));
        }
    }
    return out;
}

namespace {

std::string upper(const std::string &s) {
    std::string o = s;
    for (char &c : o) {
        if (c >= 'a' && c <= 'z') c = static_cast<char>(c - 'a' + 'A');
    }
    return o;
}

// Parses `<NAME attr=value ...>` starting at markup[i] == '<'. Returns the index after '>' or
// npos when the tag is not closed.
size_t parseTag(const std::string &m, size_t i, std::string &name, std::string &firstValue, std::string &attrText) {
    size_t close = m.find('>', i + 1);
    if (close == std::string::npos) return std::string::npos;
    std::string inner = trimAscii(m.substr(i + 1, close - i - 1));
    size_t sp = 0;
    while (sp < inner.size() && inner[sp] != ' ' && inner[sp] != '\t' && inner[sp] != '=') ++sp;
    name = upper(inner.substr(0, sp));
    attrText = trimAscii(inner.substr(sp));
    firstValue.clear();
    size_t eq = attrText.find('=');
    std::string valuePart = eq == std::string::npos ? attrText : trimAscii(attrText.substr(eq + 1));
    if (!valuePart.empty() && (valuePart[0] == '"' || valuePart[0] == '\'')) {
        char q = valuePart[0];
        size_t end = valuePart.find(q, 1);
        firstValue = valuePart.substr(1, end == std::string::npos ? std::string::npos : end - 1);
    } else {
        size_t end = valuePart.find_first_of(" \t");
        firstValue = valuePart.substr(0, end);
    }
    return close + 1;
}

}  // namespace

std::vector<TextToken> tokenizeText(const std::string &m) {
    std::vector<TextToken> tokens;
    size_t i = 0;
    while (i < m.size()) {
        char c = m[i];
        if (c == '<') {
            std::string name, value, attrs;
            size_t after = parseTag(m, i, name, value, attrs);
            if (after != std::string::npos && !name.empty()) {
                if (name == "RUBY") {
                    size_t endTag = std::string::npos;
                    // find matching </RUBY> case-insensitively
                    for (size_t k = after; k + 6 < m.size() + 1; ++k) {
                        if (m[k] == '<' && k + 1 < m.size() && m[k + 1] == '/') {
                            std::string n2, v2, a2;
                            size_t a = parseTag(m, k, n2, v2, a2);
                            if (a != std::string::npos && n2 == "/RUBY") {
                                endTag = k;
                                TextToken t;
                                t.kind = TextToken::Ruby;
                                t.text = m.substr(after, endTag - after);
                                t.ruby = value;
                                tokens.push_back(t);
                                i = a;
                                break;
                            }
                        }
                    }
                    if (endTag != std::string::npos) continue;
                    // Unclosed ruby: treat the opening tag as a tag token.
                }
                TextToken t;
                t.kind = TextToken::Tag;
                t.text = m.substr(i, after - i);
                t.tagName = name;
                t.tagValue = value;
                if (name == "BR" || name == "BR/") t.kind = TextToken::NewLine;
                tokens.push_back(t);
                i = after;
                continue;
            }
        }
        if (c == '\r') {
            ++i;
            continue;
        }
        if (c == '\n') {
            TextToken t;
            t.kind = TextToken::NewLine;
            t.text = "\n";
            tokens.push_back(t);
            ++i;
            continue;
        }
        unsigned char uc = static_cast<unsigned char>(c);
        size_t len = 1;
        if (uc >= 0xF0) len = 4;
        else if (uc >= 0xE0) len = 3;
        else if (uc >= 0xC0) len = 2;
        if (i + len > m.size()) len = m.size() - i;
        TextToken t;
        t.kind = TextToken::Char;
        t.text = m.substr(i, len);
        tokens.push_back(t);
        i += len;
    }
    return tokens;
}

static int visibleCount(const std::string &s) {
    int n = 0;
    for (uint32_t cp : utf8Decode(s)) {
        if (cp >= 0x20 && cp != 0x7F) ++n;
    }
    return n;
}

TextLength countTextLength(const std::string &markup) {
    TextLength len;
    for (const auto &t : tokenizeText(markup)) {
        switch (t.kind) {
            case TextToken::Char: len.text += visibleCount(t.text); break;
            case TextToken::Ruby:
                len.text += visibleCount(t.text);
                len.ruby += visibleCount(t.ruby);
                break;
            default: break;
        }
    }
    return len;
}

KinsokuRules::KinsokuRules() { resetToDefaults(); }

void KinsokuRules::reset() {
    head_.clear();
    end_.clear();
}

void KinsokuRules::resetToDefaults() {
    reset();
    addHeadOfLine("、。，．・：；？！ー…‥）〕］｝〉》」』】ゝゞヽヾぁぃぅぇぉっゃゅょゎァィゥェォッャュョヮヵヶ!?.,:;)]}");
    addEndOfLine("（〔［｛〈《「『【([{");
}

void KinsokuRules::addHeadOfLine(const std::string &chars) {
    for (uint32_t cp : utf8Decode(chars)) head_.insert(cp);
}

void KinsokuRules::addEndOfLine(const std::string &chars) {
    for (uint32_t cp : utf8Decode(chars)) end_.insert(cp);
}

}  // namespace diesel
