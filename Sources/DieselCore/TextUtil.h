// UTF-8 helpers, <RUBY> markup tokenizer, character counting and line-break (kinsoku) rules.
#ifndef DIESEL_TEXT_UTIL_H
#define DIESEL_TEXT_UTIL_H

#include <cstdint>
#include <set>
#include <string>
#include <vector>

namespace diesel {

std::vector<uint32_t> utf8Decode(const std::string &s);
std::string utf8Encode(uint32_t cp);
std::string utf8Encode(const std::vector<uint32_t> &cps);
std::vector<uint16_t> utf8ToUtf16(const std::string &s);

struct TextToken {
    enum Kind { Char, Ruby, Tag, NewLine };
    Kind kind = Char;
    std::string text;      // the character, the ruby base text, or the whole tag
    std::string ruby;      // ruby reading for Kind::Ruby
    std::string tagName;   // upper-case tag name for Kind::Tag (COLOR, /COLOR, BR, ...)
    std::string tagValue;  // first attribute value for Kind::Tag
};

/// Splits markup into display units: single characters, <RUBY text="..">base</RUBY> groups,
/// other <TAG ...> tokens and new lines. Tag names are case-insensitive.
std::vector<TextToken> tokenizeText(const std::string &markup);

struct TextLength {
    int text = 0;
    int ruby = 0;
};

/// Counts visible characters of the body text and of the ruby readings (tags, new lines and
/// other control characters do not count).
TextLength countTextLength(const std::string &markup);

/// Characters that may not start (head) or end (end) a line.
class KinsokuRules {
public:
    KinsokuRules();
    void reset();
    void resetToDefaults();
    void addHeadOfLine(const std::string &chars);
    void addEndOfLine(const std::string &chars);
    bool forbiddenAtHead(uint32_t cp) const { return head_.count(cp) != 0; }
    bool forbiddenAtEnd(uint32_t cp) const { return end_.count(cp) != 0; }

private:
    std::set<uint32_t> head_;
    std::set<uint32_t> end_;
};

}  // namespace diesel

#endif
