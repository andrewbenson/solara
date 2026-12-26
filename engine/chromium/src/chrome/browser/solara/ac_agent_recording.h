#ifndef CHROME_BROWSER_SOLARA_AC_AGENT_RECORDING_H_
#define CHROME_BROWSER_SOLARA_AC_AGENT_RECORDING_H_

#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <string>
#include <string_view>

namespace solara {

class AgentRecording {
 public:
  explicit AgentRecording(int fd) {
    struct stat info;
    if (fd >= 0 && fstat(fd, &info) == 0 && info.st_uid == getuid() &&
        info.st_mode == (S_IFREG | 0600) && info.st_nlink == 0 &&
        info.st_size == 0 && lseek(fd, 0, SEEK_CUR) == 0) {
      fd_ = fcntl(fd, F_DUPFD_CLOEXEC, 0);
    }
  }

  AgentRecording(const AgentRecording&) = delete;
  AgentRecording& operator=(const AgentRecording&) = delete;
  ~AgentRecording() {
    if (ready())
      close(fd_);
  }

  bool ready() const { return fd_ >= 0; }
  size_t bytes() const { return bytes_; }
  size_t remaining() const { return 128 * 1024 * 1024 - bytes_; }

  std::string SnapshotHeader() const {
    std::string header(8192, '\0');
    ssize_t n = pread(fd_, header.data(), header.size(), 0);
    if (n <= 0)
      return {};
    header.resize(static_cast<size_t>(n));
    const size_t nodes = header.find("\"nodes\"");
    if (nodes == std::string::npos)
      return {};
    const size_t comma = header.rfind(',', nodes);
    if (comma == std::string::npos)
      return {};
    header.resize(comma);
    header += '}';
    return header;
  }

  bool Append(std::string_view chunk) {
    if (!ready() || chunk.empty() || chunk.size() > remaining())
      return false;
    while (!chunk.empty()) {
      ssize_t n = write(fd_, chunk.data(), chunk.size());
      if (n < 0 && errno == EINTR)
        continue;
      if (n <= 0)
        return false;
      bytes_ += static_cast<size_t>(n);
      chunk.remove_prefix(static_cast<size_t>(n));
    }
    return true;
  }

 private:
  int fd_ = -1;
  size_t bytes_ = 0;
};

}

#endif
