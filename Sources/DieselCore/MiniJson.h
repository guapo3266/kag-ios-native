// Small JSON reader/writer for the SQPAK01 table of contents and the system configuration.
#ifndef DIESEL_MINIJSON_H
#define DIESEL_MINIJSON_H

#include <map>
#include <memory>
#include <string>
#include <vector>

namespace diesel {

class Json {
public:
    enum Kind { Null, Bool, Number, String, Array, Object };

    Json() = default;
    static Json makeBool(bool b);
    static Json makeNumber(double d);
    static Json makeString(const std::string &s);
    static Json makeArray();
    static Json makeObject();

    Kind kind() const { return kind_; }
    bool isNull() const { return kind_ == Null; }
    bool isObject() const { return kind_ == Object; }
    bool isArray() const { return kind_ == Array; }
    bool isString() const { return kind_ == String; }
    bool isNumber() const { return kind_ == Number; }

    bool asBool(bool def = false) const;
    double asNumber(double def = 0) const;
    long long asInt(long long def = 0) const;
    const std::string &asString() const;

    // Arrays
    size_t size() const;
    const Json &at(size_t i) const;
    void push(const Json &v);

    // Objects (insertion order is preserved for stable output)
    const Json &get(const std::string &key) const;
    bool has(const std::string &key) const;
    void set(const std::string &key, const Json &v);
    const std::vector<std::pair<std::string, Json>> &members() const { return members_; }
    const std::vector<Json> &items() const { return items_; }

    std::string dump() const;
    static bool parse(const std::string &text, Json &out, std::string *error);
    static bool parse(const char *data, size_t length, Json &out, std::string *error);

private:
    Kind kind_ = Null;
    bool bool_ = false;
    double number_ = 0;
    std::string string_;
    std::vector<Json> items_;
    std::vector<std::pair<std::string, Json>> members_;
    std::map<std::string, size_t> index_;

    void dumpTo(std::string &out) const;
    friend class JsonParser;
};

}  // namespace diesel

#endif
