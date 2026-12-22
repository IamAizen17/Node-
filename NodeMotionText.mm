// NodeMotionText - logs (and optionally translates) Chinese UI text in NodeMotion
// (com.shallwaystudio 1.0.6, Godot 4.7.1 custom build). arm64 only.
//
// How it works: Godot's TextServerAdvanced::_shaped_text_add_string() receives every
// string the app draws. This dylib swaps the pointer to that function inside the
// engine's function table (a data page, so no JIT is needed) with a wrapper.
//
// Files (in the app's Documents folder inside LiveContainer):
//   nodemotion_strings.txt  - every unique Chinese string drawn, one per line (written by this dylib)
//   translations.tsv        - optional, you provide it: chinese<TAB>english, one per line
//
// When the app goes to the background, the log is also copied to the clipboard.

#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>
#include <string>
#include <vector>
#include <unordered_map>
#include <unordered_set>
#include <mutex>
#include <thread>
#include <algorithm>
#include <chrono>
#include <sys/stat.h>

#ifdef __APPLE__
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#endif

namespace {

// ---- Offsets for the 1.0.6 binary (verified against its code) ----
const uintptr_t kFuncOffset = 0x8edb50;  // TextServerAdvanced::_shaped_text_add_string
const uint8_t kPrologue[16] = {0xff,0xc3,0x04,0xd1,0xfc,0x6f,0x0d,0xa9,
                               0xfa,0x67,0x0e,0xa9,0xf8,0x5f,0x0f,0xa9};

typedef bool (*AddStringFn)(void*, const void*, void**, void*, int64_t, void*, void**, void*);
AddStringFn gOrig = nullptr;

std::mutex& mu() { static std::mutex m; return m; }
std::string gDocs;
FILE* gLog = nullptr;
bool gHaveDict = false;
bool gLayoutReported = false;

std::unordered_set<std::string>& seenSet() { static std::unordered_set<std::string> s; return s; }
std::unordered_map<std::string, std::string>& exactMap() { static std::unordered_map<std::string, std::string> m; return m; }
std::vector<std::pair<std::string, std::string>>& pairList() { static std::vector<std::pair<std::string, std::string>> v; return v; }
std::unordered_map<std::string, char32_t*>& cache() { static std::unordered_map<std::string, char32_t*> m; return m; }

// ---- text helpers ----
std::string toUtf8(const char32_t* s, size_t n) {
  std::string o; o.reserve(n * 3);
  for (size_t i = 0; i < n; i++) {
    uint32_t c = (uint32_t)s[i];
    if (c < 0x80) o += (char)c;
    else if (c < 0x800) { o += (char)(0xC0 | (c >> 6)); o += (char)(0x80 | (c & 0x3F)); }
    else if (c < 0x10000) { o += (char)(0xE0 | (c >> 12)); o += (char)(0x80 | ((c >> 6) & 0x3F)); o += (char)(0x80 | (c & 0x3F)); }
    else { o += (char)(0xF0 | (c >> 18)); o += (char)(0x80 | ((c >> 12) & 0x3F)); o += (char)(0x80 | ((c >> 6) & 0x3F)); o += (char)(0x80 | (c & 0x3F)); }
  }
  return o;
}

std::u32string fromUtf8(const std::string& s) {
  std::u32string o; size_t i = 0, n = s.size();
  while (i < n) {
    uint8_t b = (uint8_t)s[i]; uint32_t c = 0xFFFD; int extra = 0;
    if (b < 0x80) { c = b; }
    else if ((b & 0xE0) == 0xC0) { c = b & 0x1F; extra = 1; }
    else if ((b & 0xF0) == 0xE0) { c = b & 0x0F; extra = 2; }
    else if ((b & 0xF8) == 0xF0) { c = b & 0x07; extra = 3; }
    i++;
    for (int k = 0; k < extra; k++) {
      if (i < n && ((uint8_t)s[i] & 0xC0) == 0x80) { c = (c << 6) | ((uint8_t)s[i] & 0x3F); i++; }
      else { c = 0xFFFD; break; }
    }
    o += (char32_t)c;
  }
  return o;
}

std::string escapeLine(const std::string& s) {
  std::string o;
  for (char ch : s) {
    if (ch == '\\') o += "\\\\";
    else if (ch == '\n') o += "\\n";
    else if (ch == '\r') o += "\\r";
    else if (ch == '\t') o += "\\t";
    else o += ch;
  }
  return o;
}

std::string unescapeLine(const std::string& s) {
  std::string o;
  for (size_t i = 0; i < s.size(); i++) {
    if (s[i] == '\\' && i + 1 < s.size()) {
      char n = s[i + 1];
      if (n == 'n') { o += '\n'; i++; }
      else if (n == 'r') { o += '\r'; i++; }
      else if (n == 't') { o += '\t'; i++; }
      else if (n == '\\') { o += '\\'; i++; }
      else o += s[i];
    } else o += s[i];
  }
  return o;
}

inline bool isCJK(uint32_t c) {
  return (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF) ||
         (c >= 0x3040 && c <= 0x30FF) || (c >= 0x3000 && c <= 0x303F) ||
         (c >= 0xFF00 && c <= 0xFFEF);
}

void logLine(const std::string& line) {
  if (!gLog) return;
  fputs(line.c_str(), gLog); fputc('\n', gLog); fflush(gLog);
}

// ---- Godot String layout in this build ----
// String = one pointer to UTF-32 data. Header before the data:
//   ptr-0x18: refcount (u64), ptr-0x10: capacity, ptr-0x08: size incl. NUL (read as u32)
bool readString(const char32_t* s, uint32_t& len) {
  if (!s) return false;
  uint32_t sz = *(const uint32_t*)((const uint8_t*)s - 8);
  if (sz < 2 || sz > 200000) return false;
  if (s[sz - 1] != 0) return false;
  len = sz - 1;
  return true;
}

// Builds a Godot-compatible String buffer that is never freed (huge refcount).
char32_t* makeGodotString(const std::u32string& u) {
  size_t n = u.size() + 1;
  uint8_t* raw = (uint8_t*)calloc(1, 24 + n * 4);
  uint64_t* h = (uint64_t*)raw;
  h[0] = (uint64_t)1 << 40; h[1] = n; h[2] = n;
  char32_t* d = (char32_t*)(raw + 24);
  if (!u.empty()) memcpy(d, u.data(), u.size() * sizeof(char32_t));
  d[u.size()] = 0;
  return d;
}

// Returns a replacement buffer or nullptr. Caller holds the lock.
char32_t* translateU8(const std::string& u8) {
  auto& c = cache();
  auto it = c.find(u8);
  if (it != c.end()) return it->second;
  std::string out; bool changed = false;
  auto ex = exactMap().find(u8);
  if (ex != exactMap().end()) { out = ex->second; changed = true; }
  else {
    out = u8;
    for (auto& p : pairList()) {
      size_t pos = 0;
      while ((pos = out.find(p.first, pos)) != std::string::npos) {
        out.replace(pos, p.first.size(), p.second);
        pos += p.second.size(); changed = true;
      }
    }
  }
  char32_t* r = changed ? makeGodotString(fromUtf8(out)) : nullptr;
  if (c.size() < 20000) c[u8] = r;
  return r;
}

void loadDictionary() {
  std::string path = gDocs + "/translations.tsv";
  FILE* f = fopen(path.c_str(), "rb");
  if (!f) { logLine("# no translations.tsv found (log-only mode)"); return; }
  std::string data; char buf[4096]; size_t r;
  while ((r = fread(buf, 1, sizeof buf, f)) > 0) data.append(buf, r);
  fclose(f);
  size_t pos = 0, count = 0;
  while (pos <= data.size()) {
    size_t e = data.find('\n', pos);
    if (e == std::string::npos) e = data.size();
    std::string line = data.substr(pos, e - pos);
    pos = e + 1;
    if (!line.empty() && line.back() == '\r') line.pop_back();
    if (line.empty() || line[0] == '#') continue;
    size_t tab = line.find('\t');
    if (tab == std::string::npos || tab == 0) continue;
    std::string zh = unescapeLine(line.substr(0, tab));
    std::string en = unescapeLine(line.substr(tab + 1));
    if (en.empty()) continue;
    exactMap()[zh] = en;
    pairList().push_back({zh, en});
    count++;
  }
  std::sort(pairList().begin(), pairList().end(),
            [](const std::pair<std::string, std::string>& a, const std::pair<std::string, std::string>& b) {
              return a.first.size() > b.first.size(); });
  gHaveDict = count > 0;
  logLine("# loaded translations.tsv: " + std::to_string(count) + " entries");
}

// ---- the hook ----
bool hookAddString(void* self, const void* rid, void** pText, void* fonts, int64_t size,
                   void* dict, void** lang, void* meta) {
  const char32_t* s = pText ? (const char32_t*)*pText : nullptr;
  if (s) {
    uint32_t len = 0;
    bool ok = readString(s, len);
    if (!gLayoutReported) {
      std::lock_guard<std::mutex> g(mu());
      if (!gLayoutReported) { gLayoutReported = true;
        logLine(ok ? "# hook active, string layout OK" : "# hook active, but first string failed layout check"); }
    }
    if (ok) {
      bool cjk = false;
      for (uint32_t i = 0; i < len; i++) if (isCJK((uint32_t)s[i])) { cjk = true; break; }
      if (cjk) {
        std::string u8 = toUtf8(s, len);
        char32_t* rep = nullptr;
        {
          std::lock_guard<std::mutex> g(mu());
          if (seenSet().size() < 100000 && seenSet().insert(u8).second) logLine(escapeLine(u8));
          if (gHaveDict) rep = translateU8(u8);
        }
        if (rep) { void* fake = (void*)rep; return gOrig(self, rid, &fake, fonts, size, dict, lang, meta); }
      }
    }
  }
  return gOrig(self, rid, pText, fonts, size, dict, lang, meta);
}

#ifdef __APPLE__
std::string docsDir() {
  NSArray* a = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
  NSString* d = a.count ? a[0] : NSTemporaryDirectory();
  [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
  return std::string([d UTF8String]);
}

void patchSlot(uintptr_t* slot, uintptr_t val, bool constSeg) {
  uintptr_t pg = (uintptr_t)slot & ~(uintptr_t)(vm_page_size - 1);
  kern_return_t kr = vm_protect(mach_task_self(), (vm_address_t)pg, vm_page_size, FALSE,
                                VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
  if (kr != KERN_SUCCESS) { logLine("# vm_protect failed: " + std::to_string((int)kr)); return; }
  *slot = val;
  if (constSeg) vm_protect(mach_task_self(), (vm_address_t)pg, vm_page_size, FALSE, VM_PROT_READ);
}

// returns 1 = patched, 0 = not yet (retry), -1 = give up. Fills 'why'.
int tryPatch(std::string& why) {
  uint32_t cnt = _dyld_image_count();
  for (uint32_t i = 0; i < cnt; i++) {
    const char* name = _dyld_get_image_name(i);
    if (!name) continue;
    const char* base = strrchr(name, '/'); base = base ? base + 1 : name;
    if (strcmp(base, "NodeMotion") != 0) continue;
    const struct mach_header_64* mh = (const struct mach_header_64*)_dyld_get_image_header(i);
    intptr_t slide = _dyld_get_image_vmaddr_slide(i);
    uintptr_t orig = (uintptr_t)mh + kFuncOffset;
    if (memcmp((const void*)orig, kPrologue, sizeof kPrologue) != 0) {
      why = "NodeMotion found but code at the target offset does not match (different app version?)";
      return -1;
    }
    gOrig = (AddStringFn)orig;
    int patched = 0;
    const struct load_command* lc = (const struct load_command*)(mh + 1);
    for (uint32_t c = 0; c < mh->ncmds; c++, lc = (const struct load_command*)((const uint8_t*)lc + lc->cmdsize)) {
      if (lc->cmd != LC_SEGMENT_64) continue;
      const struct segment_command_64* seg = (const struct segment_command_64*)lc;
      bool isConst = strcmp(seg->segname, "__DATA_CONST") == 0;
      bool isData = strcmp(seg->segname, "__DATA") == 0;
      if (!isConst && !isData) continue;
      uintptr_t start = (uintptr_t)(seg->vmaddr + slide);
      size_t bytes = isConst ? seg->vmsize : seg->filesize;
      uintptr_t* p = (uintptr_t*)start;
      for (size_t k = 0; k < bytes / 8; k++) {
        if (p[k] == orig) { patchSlot(&p[k], (uintptr_t)&hookAddString, isConst); patched++; }
      }
    }
    if (patched > 0) { why = "patched " + std::to_string(patched) + " slot(s)"; return 1; }
    why = "NodeMotion loaded but no function-table slot found yet";
    return 0;
  }
  why = "NodeMotion image not loaded yet";
  return 0;
}

void installClipboardCopy(std::string logPath) {
  [[NSNotificationCenter defaultCenter]
      addObserverForName:UIApplicationWillResignActiveNotification object:nil
      queue:[NSOperationQueue mainQueue]
      usingBlock:^(NSNotification* n) {
        NSData* d = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:logPath.c_str()]];
        if (!d.length) return;
        const uint8_t* b = (const uint8_t*)d.bytes; NSUInteger len = d.length, off = 0;
        if (len > 200000) { off = len - 200000; while (off < len && (b[off] & 0xC0) == 0x80) off++; }
        NSString* t = [[NSString alloc] initWithBytes:b + off length:len - off encoding:NSUTF8StringEncoding];
        if (t) [UIPasteboard generalPasteboard].string = t;
      }];
}

__attribute__((constructor)) void nodemotionTextInit() {
  gDocs = docsDir();
  std::string logPath = gDocs + "/nodemotion_strings.txt";
  gLog = fopen(logPath.c_str(), "ab");
  logLine("# ---- session start ----");
  loadDictionary();
  installClipboardCopy(logPath);
  std::string why;
  int r = tryPatch(why);
  if (r == 1) { logLine("# " + why); return; }
  if (r == -1) { logLine("# FAILED: " + why); return; }
  std::thread([]() {
    std::string w; int rr = 0;
    for (int i = 0; i < 400 && rr == 0; i++) {
      std::this_thread::sleep_for(std::chrono::milliseconds(150));
      rr = tryPatch(w);
    }
    if (rr == 1) logLine("# " + w);
    else logLine("# FAILED: " + w);
  }).detach();
}
#endif  // __APPLE__

}  // namespace

#ifdef NM_TEST
// Linux logic test: fake Godot strings and a fake original function.
#include <assert.h>
static std::u32string gGot; static int gCalls = 0;
static bool fakeOrig(void*, const void*, void** t, void*, int64_t, void*, void**, void*) {
  gCalls++; const char32_t* s = (const char32_t*)*t; uint32_t l = 0; gGot.clear();
  if (readString(s, l)) gGot.assign(s, l);
  return true;
}
static char32_t* mk(const std::u32string& u) { return makeGodotString(u); }
int main() {
  gDocs = "/tmp/nmdir"; mkdir(gDocs.c_str(), 0755);
  remove((gDocs + "/nodemotion_strings.txt").c_str());
  gLog = fopen((gDocs + "/nodemotion_strings.txt").c_str(), "ab");
  gOrig = fakeOrig;
  // 1 non-CJK passes through untouched
  char32_t* e1 = mk(U"Hello"); void* p1 = e1; hookAddString(0, 0, &p1, 0, 16, 0, 0, 0);
  assert(gGot == U"Hello");
  // 2 CJK, log only
  char32_t* c1 = mk(U"\u5bfc\u51fa\u89c6\u9891"); void* p2 = c1; hookAddString(0, 0, &p2, 0, 16, 0, 0, 0);
  assert(gGot == U"\u5bfc\u51fa\u89c6\u9891" && p2 == c1);
  hookAddString(0, 0, &p2, 0, 16, 0, 0, 0);  // duplicate not logged twice
  fclose(gLog); gLog = fopen((gDocs + "/nodemotion_strings.txt").c_str(), "ab");
  // 3 dictionary
  FILE* f = fopen((gDocs + "/translations.tsv").c_str(), "wb");
  fputs("# comment\n\xe5\xaf\xbc\xe5\x87\xba\xe8\xa7\x86\xe9\xa2\x91\tExport Video\n\xe5\x85\xb1\ttotal\n\xe9\xa1\xb9\titems\nA\\nB\\tC\tx\n", f); fclose(f);
  loadDictionary();
  void* p3 = c1; hookAddString(0, 0, &p3, 0, 16, 0, 0, 0);
  assert(gGot == U"Export Video");
  // 4 substring replacement
  char32_t* c2 = mk(U"\u5171 5 \u9879"); void* p4 = c2; hookAddString(0, 0, &p4, 0, 16, 0, 0, 0);
  assert(gGot == U"total 5 items");
  // 5 broken layout is passed through
  char32_t* c3 = mk(U"\u5bfc\u51fa"); *(uint32_t*)((uint8_t*)c3 - 8) = 99999999; void* p5 = c3;
  hookAddString(0, 0, &p5, 0, 16, 0, 0, 0); assert(p5 == c3);
  // 6 null string / null pointer
  void* nul = nullptr; hookAddString(0, 0, &nul, 0, 16, 0, 0, 0);
  fclose(gLog);
  FILE* g = fopen((gDocs + "/nodemotion_strings.txt").c_str(), "rb"); char b[512]; size_t n = fread(b, 1, 511, g); b[n] = 0;
  printf("calls=%d\nLOG:\n%s\nALL OK\n", gCalls, b);
}
#endif
