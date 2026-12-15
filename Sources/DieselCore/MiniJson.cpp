#include "MiniJson.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace diesel {

static const Json kNullJson;
static const std::string kEmptyString;

Json Json::makeBool(bool b) { Json j; j.kind_ = Bool; j.bool_ = b; return j; }
Json Json::makeNumber(double d) { Json j; j.kind_ = Number; j.number_ = d; return j; }
Json Json::makeString(const std::string &s) { Json j; j.kind_ = String; j.string_ = s; return j; }
Json Json::makeArray() { Json j; j.kind_ = Array; return j; }
Json Json::makeObject() { Json j; j.kind_ = Object; return j; }

bool Json::asBool(bool def) const {
    if (kind_ == Bool) return bool_;
    if (kind_ == Number) return number_ != 0;
    return def;
}

double Json::asNumber(double def) const {
    if (kind_ == Number) return number_;
    if (kind_ == Bool) return bool_ ? 1 : 0;
    if (kind_ == String) {
        char *end = nullptr;
        double d = std::strtod(string_.c_str(), &end);
        if (end && end != string_.c_str()) return d;
    }
    return def;
}

long long Json::asInt(long long def) const {
    if (kind_ == Number || kind_ == Bool || kind_ == String) {
        double d = asNumber(static_cast<double>(def));
        return static_cast<long long>(std::llround(d));
    }
    return def;
}

const std::string &Json::asString() const { return kind_ == String ? string_ : kEmptyString; }

size_t Json::size() const {
    if (kind_ == Array) return items_.size();
    if (kind_ == Object) return members_.size();
    return 0;
}

const Json &Json::at(size_t i) const { return (kind_ == Array && i < items_.size()) ? items_[i] : kNullJson; }

void Json::push(const Json &v) {
    if (kind_ != Array) { *this = makeArray(); }
    items_.push_back(v);
}

const Json &Json::get(const std::string &key) const {
    if (kind_ != Object) return kNullJson;
    auto it = index_.find(key);
    return it == index_.end() ? kNullJson : members_[it->second].second;
}

bool Json::has(const std::string &key) const { return kind_ == Object && index_.count(key) != 0; }

void Json::set(const std::string &key, const Json &v) {
    if (kind_ != Object) { *this = makeObject(); }
    auto it = index_.find(key);
    if (it != index_.end()) {
        members_[it->second].second = v;
    } else {
        index_[key] = members_.size();
        members_.emplace_back(key, v);
    }
}

static void dumpString(const std::string &s, std::string &out) {
    out.push_back('"');
    for (unsigned char c : s) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", c);
                    out += buf;
                } else {
                    out.push_back(static_cast<char>(c));
                }
        }
    }
    out.push_back('"');
}

void Json::dumpTo(std::string &out) const {
    switch (kind_) {
        case Null: out += "null"; break;
        case Bool: out += bool_ ? "true" : "false"; break;
        case Number: {
            if (std::isfinite(number_) && number_ == std::floor(number_) && std::fabs(number_) < 9.0e15) {
                char buf[32];
                std::snprintf(buf, sizeof(buf), "%lld", static_cast<long long>(number_));
                out += buf;
            } else if (std::isfinite(number_)) {
                char buf[40];
                std::snprintf(buf, sizeof(buf), "%.9g", number_);
                out += buf;
            } else {
                out += "0";
            }
            break;
        }
        case String: dumpString(string_, out); break;
        case Array: {
            out.push_back('[');
            for (size_t i = 0; i < items_.size(); ++i) {
                if (i) out.push_back(',');
                items_[i].dumpTo(out);
            }
            out.push_back(']');
            break;
        }
        case Object: {
            out.push_back('{');
            for (size_t i = 0; i < members_.size(); ++i) {
                if (i) out.push_back(',');
                dumpString(members_[i].first, out);
                out.push_back(':');
                members_[i].second.dumpTo(out);
            }
            out.push_back('}');
            break;
        }
    }
}

std::string Json::dump() const {
    std::string out;
    dumpTo(out);
    return out;
}

class JsonParser {
public:
    JsonParser(const char *p, size_t n) : p_(p), end_(p + n) {}

    bool parse(Json &out, std::string *error) {
        skipWs();
        if (!value(out, 0)) {
            if (error) *error = error_.empty() ? "invalid JSON" : error_;
            return false;
        }
        skipWs();
        if (p_ != end_) {
            if (error) *error = "trailing characters after JSON value";
            return false;
        }
        return true;
    }

private:
    const char *p_;
    const char *end_;
    std::string error_;

    void skipWs() {
        while (p_ < end_ && (*p_ == ' ' || *p_ == '\n' || *p_ == '\r' || *p_ == '\t')) ++p_;
    }

    bool fail(const char *msg) {
        if (error_.empty()) error_ = msg;
        return false;
    }

    bool literal(const char *word) {
        size_t n = std::strlen(word);
        if (static_cast<size_t>(end_ - p_) < n || std::memcmp(p_, word, n) != 0) return fail("bad literal");
        p_ += n;
        return true;
    }

    static void appendUtf8(std::string &s, unsigned cp) {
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
    }

    bool hex4(unsigned &out) {
        if (end_ - p_ < 4) return fail("short \\u escape");
        out = 0;
        for (int i = 0; i < 4; ++i) {
            char c = *p_++;
            out <<= 4;
            if (c >= '0' && c <= '9') out |= static_cast<unsigned>(c - '0');
            else if (c >= 'a' && c <= 'f') out |= static_cast<unsigned>(c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') out |= static_cast<unsigned>(c - 'A' + 10);
            else return fail("bad \\u escape");
        }
        return true;
    }

    bool string(std::string &s) {
        if (p_ >= end_ || *p_ != '"') return fail("expected string");
        ++p_;
        while (p_ < end_) {
            char c = *p_++;
            if (c == '"') return true;
            if (c != '\\') {
                s.push_back(c);
                continue;
            }
            if (p_ >= end_) break;
            char e = *p_++;
            switch (e) {
                case '"': s.push_back('"'); break;
                case '\\': s.push_back('\\'); break;
                case '/': s.push_back('/'); break;
                case 'b': s.push_back('\b'); break;
                case 'f': s.push_back('\f'); break;
                case 'n': s.push_back('\n'); break;
                case 'r': s.push_back('\r'); break;
                case 't': s.push_back('\t'); break;
                case 'u': {
                    unsigned cp;
                    if (!hex4(cp)) return false;
                    if (cp >= 0xD800 && cp <= 0xDBFF && end_ - p_ >= 6 && p_[0] == '\\' && p_[1] == 'u') {
                        p_ += 2;
                        unsigned lo;
                        if (!hex4(lo)) return false;
                        if (lo >= 0xDC00 && lo <= 0xDFFF) cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                    }
                    appendUtf8(s, cp);
                    break;
                }
                default: return fail("bad escape");
            }
        }
        return fail("unterminated string");
    }

    bool number(Json &out) {
        const char *start = p_;
        if (p_ < end_ && (*p_ == '-' || *p_ == '+')) ++p_;
        while (p_ < end_ && ((*p_ >= '0' && *p_ <= '9') || *p_ == '.' || *p_ == 'e' || *p_ == 'E' || *p_ == '-' || *p_ == '+')) ++p_;
        std::string tmp(start, p_);
        char *endp = nullptr;
        double d = std::strtod(tmp.c_str(), &endp);
        if (tmp.empty() || !endp || *endp != '\0') return fail("bad number");
        out = Json::makeNumber(d);
        return true;
    }

    bool value(Json &out, int depth) {
        if (depth > 256) return fail("JSON nested too deeply");
        skipWs();
        if (p_ >= end_) return fail("unexpected end of JSON");
        char c = *p_;
        if (c == '{') {
            ++p_;
            out = Json::makeObject();
            skipWs();
            if (p_ < end_ && *p_ == '}') { ++p_; return true; }
            for (;;) {
                skipWs();
                std::string key;
                if (!string(key)) return false;
                skipWs();
                if (p_ >= end_ || *p_ != ':') return fail("expected ':'");
                ++p_;
                Json v;
                if (!value(v, depth + 1)) return false;
                out.set(key, v);
                skipWs();
                if (p_ < end_ && *p_ == ',') { ++p_; continue; }
                if (p_ < end_ && *p_ == '}') { ++p_; return true; }
                return fail("expected ',' or '}'");
            }
        }
        if (c == '[') {
            ++p_;
            out = Json::makeArray();
            skipWs();
            if (p_ < end_ && *p_ == ']') { ++p_; return true; }
            for (;;) {
                Json v;
                if (!value(v, depth + 1)) return false;
                out.items_.push_back(std::move(v));
                skipWs();
                if (p_ < end_ && *p_ == ',') { ++p_; continue; }
                if (p_ < end_ && *p_ == ']') { ++p_; return true; }
                return fail("expected ',' or ']'");
            }
        }
        if (c == '"') {
            std::string s;
            if (!string(s)) return false;
            out = Json::makeString(s);
            return true;
        }
        if (c == 't') { out = Json::makeBool(true); return literal("true"); }
        if (c == 'f') { out = Json::makeBool(false); return literal("false"); }
        if (c == 'n') { out = Json(); return literal("null"); }
        return number(out);
    }
};

bool Json::parse(const char *data, size_t length, Json &out, std::string *error) {
    JsonParser parser(data, length);
    return parser.parse(out, error);
}

bool Json::parse(const std::string &text, Json &out, std::string *error) {
    return parse(text.data(), text.size(), out, error);
}

}  // namespace diesel
