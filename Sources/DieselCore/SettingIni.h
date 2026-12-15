// setting.ini of a Diesel game: [Init] screen size/window name/code page, [App] version/save
// path, [Font] name="media/font/file.otf" entries.
#ifndef DIESEL_SETTING_INI_H
#define DIESEL_SETTING_INI_H

#include <map>
#include <string>
#include <vector>

namespace diesel {

class IniFile {
public:
    bool parse(const std::string &text);
    /// Case-insensitive lookup; returns `def` when missing.
    std::string get(const std::string &section, const std::string &key, const std::string &def = "") const;
    int getInt(const std::string &section, const std::string &key, int def) const;
    /// Keys (original spelling) and values of one section, in file order.
    std::vector<std::pair<std::string, std::string>> section(const std::string &name) const;

private:
    struct Entry {
        std::string section, key, value;
    };
    std::vector<Entry> entries_;
};

struct DieselSettings {
    int screenWidth = 1024;
    int screenHeight = 576;
    std::string windowName;
    int codePage = 65001;
    std::string version;
    std::string savePath;
    std::map<std::string, std::string> fonts;  // font name -> normalised archive path
    IniFile ini;

    bool load(const std::string &text);
};

std::string lowerAscii(const std::string &s);
std::string trimAscii(const std::string &s);

}  // namespace diesel

#endif
