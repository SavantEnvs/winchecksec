// libFuzzer harness for winchecksec: the whole tool is checksec::Checksec(path), which hands the
// file to pe-parse (headers, sections, data directories, load config, debug dir) and uthenticode
// (Authenticode/PKCS7 via OpenSSL). Checksec only takes a path, so each input is written to a
// scratch file that is removed before returning; no state is kept between inputs.
#include <checksec.h>

#include <unistd.h>

#include <cstdint>
#include <cstdlib>
#include <string>

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    const char* tmpdir = getenv("TMPDIR");
    std::string path = std::string(tmpdir && *tmpdir ? tmpdir : "/tmp") + "/winchecksec-XXXXXX";
    int fd = mkstemp(&path[0]);
    if (fd < 0) abort();
    size_t off = 0;
    while (off < size) {
        ssize_t n = write(fd, data + off, size - off);
        if (n <= 0) {
            close(fd);
            unlink(path.c_str());
            abort();
        }
        off += static_cast<size_t>(n);
    }
    close(fd);

    int ret = 0;
    try {
        checksec::Checksec c(path);
        // Every mitigation query, as main.cpp's JSON/text output does.
        (void)c.isDynamicBase();
        (void)c.isASLR();
        (void)c.isHighEntropyVA();
        (void)c.isForceIntegrity();
        (void)c.isIsolation();
        (void)c.isNX();
        (void)c.isSEH();
        (void)c.isCFG();
        (void)c.isRFG();
        (void)c.isSafeSEH();
        (void)c.isGS();
        (void)c.isAuthenticode();
        (void)c.isDotNET();
        (void)c.isCetCompat();
    } catch (checksec::ChecksecError&) {
        ret = -1;  // not a parseable PE: nothing to learn from this input
    }
    unlink(path.c_str());
    return ret;
}
