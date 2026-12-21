// Whole-file reads and safe replacement of save files.
#ifndef DIESEL_FILE_UTIL_H
#define DIESEL_FILE_UTIL_H

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace diesel {

bool fileExists(const std::string &path);

/// Reads a whole file. False when it cannot be opened or read completely (`out` is then empty).
bool readWholeFile(const std::string &path, std::vector<uint8_t> &out);

/// Moves `from` over `to` in one step: `to` always holds its old or its new contents, never
/// neither, even if the app is closed halfway.
bool replaceFile(const std::string &from, const std::string &to);

/// Writes `path` through `path`.tmp and replaces it only once every byte reached the file. When
/// the write fails (for example, the device is full) the previous file stays as it was.
bool writeFileSafely(const std::string &path, const void *data, size_t size);

}  // namespace diesel

#endif
