// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#include "windows_composition_registry.h"

#include <dbghelp.h>
#include <dwmapi.h>

#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <mutex>
#include <new>
#include <utility>

#pragma comment(lib, "dbghelp.lib")

namespace media_kit_video {
namespace composition {

namespace {

constexpr const char* kChannelPrefix =
    "com.alexmercerind/media_kit_video/composition/v1";
constexpr const char* kOverlayChannelName =
    "com.alexmercerind/media_kit_video/windows_overlay/v1";

const Map* MapOrNull(const Value* value) {
  return value ? AsMap(*value) : nullptr;
}

void WriteCrashLine(const std::string& line) {
  OutputDebugStringA(line.c_str());
  HANDLE err = GetStdHandle(STD_ERROR_HANDLE);
  if (err && err != INVALID_HANDLE_VALUE) {
    DWORD written = 0;
    WriteFile(err, line.data(), static_cast<DWORD>(line.size()), &written,
              nullptr);
    WriteFile(err, "\r\n", 2, &written, nullptr);
  }
}

void DumpCrashTrace(const char* kind, unsigned long code) {
  static std::mutex dumpMutex;
  std::lock_guard<std::mutex> lock(dumpMutex);
  SymSetOptions(SYMOPT_LOAD_LINES | SYMOPT_UNDNAME | SYMOPT_DEFERRED_LOADS);
  HANDLE process = GetCurrentProcess();
  SymInitialize(process, nullptr, TRUE);

  char header[256];
  sprintf_s(header, sizeof(header), "[WinCompCrash] kind=%s code=0x%08lX tid=%lu",
            kind, code, static_cast<unsigned long>(GetCurrentThreadId()));
  WriteCrashLine(header);

  void* frames[48] = {};
  const USHORT count = CaptureStackBackTrace(0, 48, frames, nullptr);
  for (USHORT i = 0; i < count; ++i) {
    DWORD64 addr = reinterpret_cast<DWORD64>(frames[i]);
    HMODULE mod = nullptr;
    std::string modName = "?";
    unsigned long long rva = 0;
    if (GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                               GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                           reinterpret_cast<LPCSTR>(addr), &mod) &&
        mod) {
      char path[MAX_PATH] = {};
      if (GetModuleFileNameA(mod, path, MAX_PATH) > 0) {
        const char* slash = strrchr(path, '\\');
        modName = slash ? slash + 1 : path;
      }
      rva = static_cast<unsigned long long>(addr -
                                            reinterpret_cast<DWORD64>(mod));
    }
    alignas(SYMBOL_INFO) unsigned char symbolBuf[
        sizeof(SYMBOL_INFO) + 256] = {};
    auto* sym = reinterpret_cast<SYMBOL_INFO*>(symbolBuf);
    sym->SizeOfStruct = sizeof(SYMBOL_INFO);
    sym->MaxNameLen = 255;
    DWORD64 disp = 0;
    char line[512];
    if (SymFromAddr(process, addr, &disp, sym)) {
      sprintf_s(line, sizeof(line), "  #%02u 0x%llx %s!%s+0x%llx (rva=0x%llx)",
                static_cast<unsigned>(i), static_cast<unsigned long long>(addr),
                modName.c_str(), sym->Name,
                static_cast<unsigned long long>(disp), rva);
    } else {
      sprintf_s(line, sizeof(line), "  #%02u 0x%llx %s+0x%llx",
                static_cast<unsigned>(i),
                static_cast<unsigned long long>(addr), modName.c_str(), rva);
    }
    WriteCrashLine(line);
  }
}

LONG WINAPI OnUnhandledCrash(EXCEPTION_POINTERS*) {
  DumpCrashTrace("sehUnhandled", 0);
  _exit(91);
}
void WINAPI OnPureCallCrash() {
  DumpCrashTrace("pureVirtualCall", 0);
  _exit(92);
}
void WINAPI OnInvalidParamCrash(const wchar_t*, const wchar_t*, const wchar_t*,
                                unsigned int, uintptr_t) {
  DumpCrashTrace("invalidParam", 0);
  _exit(93);
}
[[noreturn]] void OnTerminateCrash() {
  DumpCrashTrace("stdTerminate", 0);
  _exit(94);
}
void OnSigabrtCrash(int) {
  DumpCrashTrace("sigabrt", 0);
  _exit(95);
}

void InstallCrashDiagnosticsOnce() {
  static std::once_flag once;
  std::call_once(once, []() {
    SetUnhandledExceptionFilter(OnUnhandledCrash);
    _set_purecall_handler(OnPureCallCrash);
    _set_invalid_parameter_handler(OnInvalidParamCrash);
    std::set_terminate(OnTerminateCrash);
    std::signal(SIGABRT, OnSigabrtCrash);
  });
}

Map EmptyMapOrCopy(const Value* value) {
  if (const Map* m = MapOrNull(value)) {
    return *m;
  }
  return Map{};
}

int64_t ReadInt64(const Map& map, const char* key, int64_t fallback) {
  return IntOpt(Find(map, key)).value_or(fallback);
}

std::optional<int64_t> ReadOptionalInt64(const Map& map, const char* key) {
  return IntOpt(Find(map, key));
}

std::string ReadString(const Map& map,
                       const char* key,
                       const std::string& fallback) {
  return StrOpt(Find(map, key)).value_or(fallback);
}

bool ReadBool(const Map& map, const char* key, bool fallback) {
  return BoolOpt(Find(map, key)).value_or(fallback);
}

double ReadDouble(const Map& map, const char* key, double fallback) {
  return DoubleOpt(Find(map, key)).value_or(fallback);
}

std::optional<int64_t> ParseHandleValue(const Map& dict, const Map& payload) {
  const Value* raw = Find(dict, "handle");
  if (!raw) {
    raw = Find(payload, "handle");
  }
  if (!raw) {
    return std::nullopt;
  }
  if (const auto intVal = IntOpt(raw); intVal.has_value()) {
    return *intVal;
  }
  if (const auto strVal = StrOpt(raw); strVal.has_value() && !strVal->empty()) {
    char* end = nullptr;
    const long long parsed = std::strtoll(strVal->c_str(), &end, 10);
    if (end != strVal->c_str() && end != nullptr && *end == '\0') {
      return static_cast<int64_t>(parsed);
    }
  }
  return std::nullopt;
}

// Natural ABI layout: on x64 pvData must sit at offset 8 and cbData is a
// 32-bit ULONG (total size 24). Never pack this struct to 4 bytes.
struct AccentPolicy {
  DWORD AccentState;
  DWORD AccentFlags;
  DWORD GradientColor;
  DWORD AnimationId;
};

struct WindowCompositionAttributeData {
  DWORD Attrib;
  void* pvData;
  DWORD cbData;
};

using SetWindowCompositionAttributeFn = BOOL(WINAPI*)(HWND, void*);

bool ApplyWindowAccentApi(HWND hwnd, DWORD accentState, DWORD accentFlags) {
  if (!hwnd) {
    return false;
  }
  const HMODULE user32 = GetModuleHandleW(L"user32.dll");
  if (!user32) {
    return false;
  }
  auto fn = reinterpret_cast<SetWindowCompositionAttributeFn>(
      reinterpret_cast<void*>(GetProcAddress(
          user32, "SetWindowCompositionAttribute")));
  if (!fn) {
    return false;
  }
  AccentPolicy policy{accentState, accentFlags, 0, 0};
  WindowCompositionAttributeData data{19 /* WCA_ACCENT_POLICY */, &policy,
                                      sizeof(policy)};
  return fn(hwnd, &data) != FALSE;
}

}  // namespace

std::unique_ptr<flutter::StreamHandlerError<Value>>
WindowsCompositionRegistry::OverlayEventStreamHandler::OnListenInternal(
    const Value* arguments,
    std::unique_ptr<flutter::EventSink<Value>>&& events) {
  (void)arguments;
  if (auto owner = owner_.lock()) {
    owner->OnListen(std::move(events));
  }
  return nullptr;
}

std::unique_ptr<flutter::StreamHandlerError<Value>>
WindowsCompositionRegistry::OverlayEventStreamHandler::OnCancelInternal(
    const Value* arguments) {
  (void)arguments;
  if (auto owner = owner_.lock()) {
    owner->OnCancel();
  }
  return nullptr;
}

WindowsCompositionRegistry::WindowsCompositionRegistry(
    flutter::PluginRegistrarWindows* registrar)
    : registrar_(registrar) {
  InstallCrashDiagnosticsOnce();
  mainThreadId_ = GetCurrentThreadId();
  if (registrar_ && registrar_->GetView()) {
    viewHwnd_ = registrar_->GetView()->GetNativeWindow();
    rootHwnd_ = ::GetAncestor(viewHwnd_, GA_ROOT);
    if (!rootHwnd_) {
      rootHwnd_ = viewHwnd_;
    }
  }
}

WindowsCompositionRegistry::~WindowsCompositionRegistry() {
  destroyed_ = true;

  if (eventChannel_) {
    eventChannel_->SetStreamHandler(nullptr);
    eventChannel_.reset();
  }
  sharedCommandChannel_.reset();
  perHostChannels_.clear();
  overlayChannel_.reset();

  std::vector<std::shared_ptr<WindowsCompositionSession>> toRelease;
  {
    std::lock_guard<std::mutex> lock(sessionsMutex_);
    for (auto& kv : sessions_) {
      toRelease.push_back(kv.second);
    }
    sessions_.clear();
    coreOwners_.clear();
  }
  for (const auto& session : toRelease) {
    session->Release();
  }

  {
    std::lock_guard<std::mutex> lock(eventMutex_);
    eventSink_.reset();
    eventQueue_.clear();
  }
  {
    std::lock_guard<std::mutex> lock(mainTasksMutex_);
    mainTasks_.clear();
    mainTaskMessagePosted_ = false;
  }

  if (windowProcDelegateId_ >= 0 && registrar_) {
    registrar_->UnregisterTopLevelWindowProcDelegate(windowProcDelegateId_);
    windowProcDelegateId_ = -1;
  }

  if (taskHwnd_) {
    HWND hwnd = taskHwnd_;
    taskHwnd_ = nullptr;
    SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
    if (GetCurrentThreadId() == mainThreadId_) {
      DestroyWindow(hwnd);
    } else {
      PostMessageW(hwnd, kTaskWindowDestroyMessage, 0, 0);
    }
  }

  if (rootAccentActive_) {
    ApplyRootAccent(false);
  }
}

LRESULT CALLBACK WindowsCompositionRegistry::TaskWindowProc(
    HWND hwnd,
    UINT message,
    WPARAM wParam,
    LPARAM lParam) {
  if (message == WM_NCCREATE) {
    const auto* cs = reinterpret_cast<const CREATESTRUCTW*>(lParam);
    SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                      reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
    return DefWindowProcW(hwnd, message, wParam, lParam);
  }
  if (message == kCompositionTaskMessage) {
    auto* self = reinterpret_cast<WindowsCompositionRegistry*>(
        GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (self && GetCurrentThreadId() == self->mainThreadId_) {
      self->DrainMainThreadTasks();
    }
    return 0;
  }
  if (message == kTaskWindowDestroyMessage) {
    SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
    DestroyWindow(hwnd);
    return 0;
  }
  return DefWindowProcW(hwnd, message, wParam, lParam);
}

void WindowsCompositionRegistry::EnsureTaskWindow() {
  if (taskHwnd_ || GetCurrentThreadId() != mainThreadId_) {
    return;
  }
  static std::once_flag onceFlag;
  static ATOM taskClassAtom = 0;
  std::call_once(onceFlag, []() {
    WNDCLASSEXW wc = {};
    wc.cbSize = sizeof(WNDCLASSEXW);
    wc.lpfnWndProc = &WindowsCompositionRegistry::TaskWindowProc;
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.lpszClassName = L"MediaKitCompositionTaskWindow";
    taskClassAtom = RegisterClassExW(&wc);
  });
  taskHwnd_ = CreateWindowExW(0, L"MediaKitCompositionTaskWindow", L"",
                              0, 0, 0, 0, 0, HWND_MESSAGE, nullptr,
                              GetModuleHandleW(nullptr), this);
  if (!taskHwnd_ && taskClassAtom == 0) {
    return;
  }
}

void WindowsCompositionRegistry::RegisterChannels() {
  if (!registrar_ || !registrar_->messenger()) {
    return;
  }
  EnsureTaskWindow();
  std::weak_ptr<WindowsCompositionRegistry> weak = weak_from_this();

  eventChannel_ = std::make_unique<flutter::EventChannel<Value>>(
      registrar_->messenger(),
      std::string(kChannelPrefix) + "/events",
      &flutter::StandardMethodCodec::GetInstance());
  eventChannel_->SetStreamHandler(
      std::make_unique<OverlayEventStreamHandler>(weak));

  sharedCommandChannel_ = std::make_shared<flutter::MethodChannel<Value>>(
      registrar_->messenger(), std::string(kChannelPrefix) + "/commands",
      &flutter::StandardMethodCodec::GetInstance());
  sharedCommandChannel_->SetMethodCallHandler(
      [weak](const flutter::MethodCall<Value>& call,
             std::unique_ptr<flutter::MethodResult<Value>> result) {
        if (auto self = weak.lock()) {
          self->HandleMethodCall(std::nullopt, call, std::move(result));
        } else {
          result->Error("unavailable", "RegistryDestroyed");
        }
      });

  overlayChannel_ = std::make_unique<flutter::MethodChannel<Value>>(
      registrar_->messenger(), kOverlayChannelName,
      &flutter::StandardMethodCodec::GetInstance());
  overlayChannel_->SetMethodCallHandler(
      [weak](const flutter::MethodCall<Value>& call,
             std::unique_ptr<flutter::MethodResult<Value>> result) {
        if (auto self = weak.lock()) {
          self->HandleOverlayChannel(call, std::move(result));
        } else {
          result->Error("unavailable", "RegistryDestroyed");
        }
      });

  if (registrar_) {
    windowProcDelegateId_ = registrar_->RegisterTopLevelWindowProcDelegate(
        [weak](HWND hwnd, UINT message, WPARAM wparam,
               LPARAM lparam) -> std::optional<LRESULT> {
          if (auto self = weak.lock()) {
            return self->HandleWindowProc(hwnd, message, wparam, lparam);
          }
          return std::nullopt;
        });
  }
}

void WindowsCompositionRegistry::EnsurePerHostChannel(
    const std::string& hostId) {
  if (hostId.empty() || perHostChannels_.count(hostId) > 0 || !registrar_ ||
      !registrar_->messenger()) {
    return;
  }
  std::weak_ptr<WindowsCompositionRegistry> weak = weak_from_this();
  auto channel = std::make_shared<flutter::MethodChannel<Value>>(
      registrar_->messenger(), std::string(kChannelPrefix) + "/commands/" + hostId,
      &flutter::StandardMethodCodec::GetInstance());
  channel->SetMethodCallHandler(
      [weak, hostId](const flutter::MethodCall<Value>& call,
                     std::unique_ptr<flutter::MethodResult<Value>> result) {
        if (auto self = weak.lock()) {
          self->HandleMethodCall(hostId, call, std::move(result));
        } else {
          result->Error("unavailable", "RegistryDestroyed");
        }
      });
  perHostChannels_[hostId] = std::move(channel);
}

int64_t WindowsCompositionRegistry::lastEventSeqForHost(
    const std::string& hostId) const {
  std::lock_guard<std::mutex> lock(eventMutex_);
  const auto it = eventSeqByHost_.find(hostId);
  return it != eventSeqByHost_.end() ? it->second : 0;
}

void WindowsCompositionRegistry::EnqueueEvent(
    const std::string& hostId,
    int64_t bindingId,
    int64_t outputEpoch,
    int64_t mediaGen,
    int64_t timelineGen,
    const std::string& eventName,
    const Map& payload) {
  if (destroyed_) {
    return;
  }
  Map envelope;
  bool scheduleDrain = false;
  {
    std::lock_guard<std::mutex> lock(eventMutex_);
    const auto it = eventSeqByHost_.find(hostId);
    const int64_t seq = (it != eventSeqByHost_.end() ? it->second : 0) + 1;
    eventSeqByHost_[hostId] = seq;
    if (eventName == "status") {
      lastStatusPayloadByHost_[hostId] = payload;
    }
    envelope[Value("v")] = MakeInt(1);
    envelope[Value("hostId")] = Value(hostId);
    envelope[Value("bindingId")] = MakeInt(bindingId);
    envelope[Value("outputEpoch")] = MakeInt(outputEpoch);
    envelope[Value("mediaGen")] = MakeInt(mediaGen);
    envelope[Value("timelineGen")] = MakeInt(timelineGen);
    envelope[Value("eventSeq")] = MakeInt(seq);
    envelope[Value("op")] = Value(eventName);
    envelope[Value("event")] = Value(eventName);
    envelope[Value("payload")] = Value(payload);
    eventQueue_.push_back(std::move(envelope));

    constexpr size_t kMaxPendingEvents = 256;
    while (eventQueue_.size() > kMaxPendingEvents) {
      eventQueue_.pop_front();
    }

    if (eventSink_ && !eventDrainScheduled_) {
      eventDrainScheduled_ = true;
      scheduleDrain = true;
    }
  }
  if (scheduleDrain) {
    std::weak_ptr<WindowsCompositionRegistry> weak = weak_from_this();
    PostMainTask([weak]() {
      if (auto self = weak.lock()) {
        self->DrainEventQueue();
      }
    });
  }
}

void WindowsCompositionRegistry::OnListen(
    std::unique_ptr<flutter::EventSink<Value>> events) {
  bool scheduleDrain = false;
  {
    std::lock_guard<std::mutex> lock(eventMutex_);
    eventSink_ = std::shared_ptr<flutter::EventSink<Value>>(std::move(events));
    if (!eventQueue_.empty() && !eventDrainScheduled_) {
      eventDrainScheduled_ = true;
      scheduleDrain = true;
    }
  }
  if (scheduleDrain) {
    std::weak_ptr<WindowsCompositionRegistry> weak = weak_from_this();
    PostMainTask([weak]() {
      if (auto self = weak.lock()) {
        self->DrainEventQueue();
      }
    });
  }
}

void WindowsCompositionRegistry::OnCancel() {
  std::lock_guard<std::mutex> lock(eventMutex_);
  eventSink_.reset();
  eventDrainScheduled_ = false;
}

void WindowsCompositionRegistry::DrainEventQueue() {
  while (true) {
    Map next;
    std::shared_ptr<flutter::EventSink<Value>> sink;
    {
      std::lock_guard<std::mutex> lock(eventMutex_);
      if (eventQueue_.empty() || !eventSink_) {
        eventDrainScheduled_ = false;
        return;
      }
      next = std::move(eventQueue_.front());
      eventQueue_.pop_front();
      sink = eventSink_;
    }
    sink->Success(Value(next));
  }
}

void WindowsCompositionRegistry::PostMainTask(std::function<void()> task) {
  postTaskCalls_.fetch_add(1);
  if (!task || destroyed_) {
    return;
  }
  bool needPost = false;
  {
    std::lock_guard<std::mutex> lock(mainTasksMutex_);
    if (destroyed_) {
      return;
    }
    mainTasks_.push_back(std::move(task));
    if (!mainTaskMessagePosted_) {
      mainTaskMessagePosted_ = true;
      needPost = true;
    }
  }
  if (needPost) {
    HWND target = taskHwnd_ ? taskHwnd_ : rootHwnd_;
    if (target) {
      postMsgAttempts_.fetch_add(1);
      SetLastError(0);
      const BOOL ok =
          PostMessageW(target, kCompositionTaskMessage, 0, 0);
      if (ok) {
        postMsgOk_.fetch_add(1);
      } else {
        lastPostError_.store(static_cast<uint32_t>(GetLastError()));
        std::lock_guard<std::mutex> lock(mainTasksMutex_);
        mainTaskMessagePosted_ = false;
      }
    }
  }
}

void WindowsCompositionRegistry::DrainMainThreadTasks() {
  drainCalls_.fetch_add(1);
  if (drainingMainTasks_) {
    return;
  }
  drainingMainTasks_ = true;
  while (true) {
    std::function<void()> task;
    {
      std::lock_guard<std::mutex> lock(mainTasksMutex_);
      if (mainTasks_.empty() || destroyed_) {
        mainTasks_.clear();
        mainTaskMessagePosted_ = false;
        drainingMainTasks_ = false;
        return;
      }
      task = std::move(mainTasks_.front());
      mainTasks_.pop_front();
    }
    task();
    tasksExecuted_.fetch_add(1);
  }
}

std::optional<LRESULT> WindowsCompositionRegistry::HandleWindowProc(
    HWND hwnd,
    UINT message,
    WPARAM wparam,
    LPARAM lparam) {
  (void)hwnd;
  (void)wparam;
  (void)lparam;
  if (message == kCompositionTaskMessage) {
    wndProcTaskMsgSeen_.fetch_add(1);
    DrainMainThreadTasks();
    return std::nullopt;
  }
  if (message == WM_MOVE || message == WM_SIZE || message == WM_DPICHANGED ||
      message == WM_DISPLAYCHANGE || message == WM_WINDOWPOSCHANGED ||
      message == WM_SHOWWINDOW) {
    std::vector<std::shared_ptr<WindowsCompositionSession>> sessionsCopy;
    {
      std::lock_guard<std::mutex> lock(sessionsMutex_);
      for (const auto& kv : sessions_) {
        sessionsCopy.push_back(kv.second);
      }
    }
    for (const auto& session : sessionsCopy) {
      session->wakeRenderThreadFromMainThread();
    }
  }
  return std::nullopt;
}

std::shared_ptr<WindowsCompositionSession> WindowsCompositionRegistry::FindSession(
    const std::string& hostId) const {
  std::lock_guard<std::mutex> lock(sessionsMutex_);
  const auto it = sessions_.find(hostId);
  return it != sessions_.end() ? it->second : nullptr;
}

void WindowsCompositionRegistry::RemoveSessionFromMaps(
    const std::string& hostId,
    const WindowsCompositionSession* expected) {
  std::lock_guard<std::mutex> lock(sessionsMutex_);
  const auto it = sessions_.find(hostId);
  if (it == sessions_.end()) {
    return;
  }
  if (expected != nullptr && it->second.get() != expected) {
    return;
  }
  const int64_t coreHandle = it->second->mpvHandleValue();
  const auto ownerIt = coreOwners_.find(coreHandle);
  if (ownerIt != coreOwners_.end() && ownerIt->second == hostId) {
    coreOwners_.erase(ownerIt);
  }
  sessions_.erase(it);
}

void WindowsCompositionRegistry::HandleMethodCall(
    std::optional<std::string> channelHostId,
    const flutter::MethodCall<Value>& call,
    std::unique_ptr<flutter::MethodResult<Value>> result) {
  const Map dict = EmptyMapOrCopy(call.arguments());
  const auto version = IntOpt(Find(dict, "v"));
  if (!version.has_value() || *version != 1) {
    result->Error("unsupportedVersion", "v");
    return;
  }
  std::string hostId = StrOpt(Find(dict, "hostId")).value_or(
      channelHostId.value_or(std::string()));
  if (hostId.empty()) {
    result->Error("invalidArgument", "hostId");
    return;
  }
  const std::string op = StrOpt(Find(dict, "op")).value_or(call.method_name());

  if (op == "prepare") {
    HandlePrepare(hostId, dict, result);
  } else if (op == "snapshot") {
    HandleSnapshot(hostId, dict, result);
  } else if (op == "detach") {
    HandleDetach(hostId, result);
  } else if (op == "cancelPrepare") {
    HandleCancelPrepare(hostId, dict, result);
  } else {
    HandleSessionCommand(hostId, op, dict, result);
  }
}

void WindowsCompositionRegistry::HandlePrepare(
    const std::string& hostId,
    const Map& dict,
    std::unique_ptr<flutter::MethodResult<Value>>& result) {
  const Map payload = PayloadMap(dict);
  const int64_t attemptId =
      IntOpt(Find(dict, "attemptId"))
          .value_or(IntOpt(Find(payload, "attemptId")).value_or(1));
  const auto handleValue = ParseHandleValue(dict, payload);
  if (!handleValue.has_value() || *handleValue == 0) {
    result->Error("invalidArgument", "handle");
    return;
  }
  const Map* optionsMap = MapOrNull(Find(dict, "options"));
  if (!optionsMap) {
    optionsMap = MapOrNull(Find(payload, "options"));
  }
  SessionOptions options =
      optionsMap ? SessionOptions::fromMap(*optionsMap) : SessionOptions{};
  EnsurePerHostChannel(hostId);

  std::shared_ptr<WindowsCompositionSession> previous;
  {
    std::lock_guard<std::mutex> lock(sessionsMutex_);
    const auto it = sessions_.find(hostId);
    if (it != sessions_.end()) {
      const auto& existing = it->second;
      if (existing->attemptId() == attemptId &&
          existing->state() != SessionState::released &&
          existing->state() != SessionState::failed) {
        Map response;
        response[Value("v")] = MakeInt(1);
        response[Value("hostId")] = Value(hostId);
        response[Value("bindingId")] = MakeInt(existing->bindingId());
        response[Value("outputEpoch")] = MakeInt(existing->outputEpoch());
        result->Success(Value(response));
        return;
      }
    }
    const auto ownerIt = coreOwners_.find(*handleValue);
    if (ownerIt != coreOwners_.end() && ownerIt->second != hostId) {
      result->Error("busy", "coreAlreadyOwned");
      return;
    }
  }

  // Release any previous binding for this host outside locks.
  previous = FindSession(hostId);
  if (previous) {
    RemoveSessionFromMaps(hostId, previous.get());
    previous->Release();
  }

  int64_t bindingId = 0;
  int64_t outputEpoch = 0;
  {
    std::lock_guard<std::mutex> lock(sessionsMutex_);
    bindingId = ++bindingCounter_;
    outputEpoch = ++outputEpochCounter_;
  }

  SessionCallbacks callbacks;
  std::weak_ptr<WindowsCompositionRegistry> weak = weak_from_this();
  callbacks.emitEvent = [weak](const std::string& eventHostId, int64_t bindingId,
                               int64_t outputEpoch, int64_t mediaGen,
                               int64_t timelineGen, const std::string& eventName,
                               const Map& payload) {
    if (auto self = weak.lock()) {
      self->EnqueueEvent(eventHostId, bindingId, outputEpoch, mediaGen,
                         timelineGen, eventName, payload);
    }
  };
  callbacks.postToMain = [weak](std::function<void()> task) {
    if (auto self = weak.lock()) {
      self->PostMainTask(std::move(task));
    }
  };
  callbacks.onNativePresentationChanged =
      [weak](const std::string& eventHostId, bool active) {
        if (auto self = weak.lock()) {
          if (GetCurrentThreadId() == self->mainThreadId_) {
            self->HandleNativePresentationChanged(eventHostId, active);
          } else {
            self->PostMainTask([weak, eventHostId, active]() {
              if (auto inner = weak.lock()) {
                inner->HandleNativePresentationChanged(eventHostId, active);
              }
            });
          }
        }
      };

  RefreshRootHwnd();
  auto session = std::make_shared<WindowsCompositionSession>(
      hostId, attemptId, bindingId, outputEpoch, *handleValue, options,
      rootHwnd_, viewHwnd_, registrar_ ? registrar_->texture_registrar() : nullptr,
      std::move(callbacks));

  {
    std::lock_guard<std::mutex> lock(sessionsMutex_);
    const auto ownerIt = coreOwners_.find(*handleValue);
    if (ownerIt != coreOwners_.end() && ownerIt->second != hostId) {
      result->Error("busy", "coreAlreadyOwned");
      return;
    }
    coreOwners_[*handleValue] = hostId;
    sessions_[hostId] = session;
  }

  Map response;
  response[Value("v")] = MakeInt(1);
  response[Value("hostId")] = Value(hostId);
  response[Value("bindingId")] = MakeInt(bindingId);
  response[Value("outputEpoch")] = MakeInt(outputEpoch);
  if (!session->supportsGraphics()) {
    response[Value("unsupportedGraphics")] = Value(options.graphics);
  }
  result->Success(Value(response));

  if (!session->supportsGraphics()) {
    session->failImmediatelyOnMainThread("unsupportedGraphics:" +
                                         options.graphics);
  } else {
    session->Start();
  }
}

void WindowsCompositionRegistry::HandleSnapshot(
    const std::string& hostId,
    const Map& dict,
    std::unique_ptr<flutter::MethodResult<Value>>& result) {
  const Map payload = PayloadMap(dict);
  const bool resetPerf =
      BoolOpt(Find(dict, "resetPerf"))
          .value_or(BoolOpt(Find(payload, "resetPerf")).value_or(false));
  auto session = FindSession(hostId);
  if (session) {
    result->Success(Value(
        session->snapshotWire(resetPerf, lastEventSeqForHost(hostId))));
    return;
  }
  {
    std::lock_guard<std::mutex> lock(eventMutex_);
    const auto cached = lastStatusPayloadByHost_.find(hostId);
    if (cached != lastStatusPayloadByHost_.end()) {
      result->Success(Value(cached->second));
      return;
    }
  }
  Map fallback;
  fallback[Value("v")] = MakeInt(1);
  fallback[Value("hostId")] = Value(hostId);
  fallback[Value("state")] = Value("initializing");
  fallback[Value("nativeReady")] = Value(false);
  fallback[Value("lastEventSeq")] = MakeInt(lastEventSeqForHost(hostId));
  result->Success(Value(fallback));
}

void WindowsCompositionRegistry::HandleDetach(
    const std::string& hostId,
    std::unique_ptr<flutter::MethodResult<Value>>& result) {
  auto session = FindSession(hostId);
  if (session) {
    RemoveSessionFromMaps(hostId, session.get());
    session->Release();
  }
  result->Success(Value(AckMap("accepted")));
}

void WindowsCompositionRegistry::HandleCancelPrepare(
    const std::string& hostId,
    const Map& dict,
    std::unique_ptr<flutter::MethodResult<Value>>& result) {
  const Map payload = PayloadMap(dict);
  const auto attemptId = IntOpt(Find(dict, "attemptId")).has_value()
                             ? IntOpt(Find(dict, "attemptId"))
                             : IntOpt(Find(payload, "attemptId"));
  auto session = FindSession(hostId);
  const bool matches =
      session != nullptr &&
      (!attemptId.has_value() || session->attemptId() == *attemptId);
  const bool shouldRelease =
      session != nullptr && matches && session->state() != SessionState::ready;

  bool detached = false;
  if (shouldRelease && session) {
    RemoveSessionFromMaps(hostId, session.get());
    session->cancelPrepareMainThread();
    detached = true;
  } else if (!matches) {
    detached = true;
  }
  Map reply = AckMap("accepted");
  reply[Value("detached")] = Value(detached);
  result->Success(Value(reply));
}

void WindowsCompositionRegistry::HandleSessionCommand(
    const std::string& hostId,
    const std::string& op,
    const Map& dict,
    std::unique_ptr<flutter::MethodResult<Value>>& result) {
  auto session = FindSession(hostId);
  if (!session) {
    result->Success(Value(AckMap("stale")));
    return;
  }
  const Map payload = PayloadMap(dict);
  const auto timelineGen = IntOpt(Find(dict, "timelineGen")).has_value()
                               ? IntOpt(Find(dict, "timelineGen"))
                               : IntOpt(Find(payload, "timelineGen"));

  if (op == "beginMedia") {
    const int64_t gen =
        IntOpt(Find(payload, "mediaGen"))
            .value_or(IntOpt(Find(dict, "mediaGen")).value_or(0));
    const int64_t token = ReadInt64(payload, "requestToken", 0);
    result->Success(Value(session->beginMedia(gen, token)));
  } else if (op == "resetTimeline") {
    const int64_t gen =
        IntOpt(Find(payload, "timelineGen"))
            .value_or(IntOpt(Find(dict, "timelineGen")).value_or(0));
    const std::string reason = ReadString(payload, "reason", "");
    const int64_t targetUs =
        IntOpt(Find(payload, "targetUs"), 0).value_or(-1);
    result->Success(Value(session->resetTimeline(gen, reason, targetUs)));
  } else if (op == "viewport") {
    const int64_t revision =
        IntOpt(Find(payload, "revision"))
            .value_or(IntOpt(Find(dict, "seq")).value_or(0));
    const std::string fit = ReadString(payload, "fit", "contain");
    const std::optional<double> aspect =
        DoubleOpt(Find(payload, "aspectOverride"));
    const Map insets = EmptyMapOrCopy(Find(payload, "safeInsets"));
    result->Success(Value(session->setViewport(
        revision, fit, aspect, ReadDouble(insets, "top", 0.0),
        ReadDouble(insets, "right", 0.0), ReadDouble(insets, "bottom", 0.0),
        ReadDouble(insets, "left", 0.0))));
  } else if (op == "color") {
    result->Success(Value(session->setColor(
        ReadInt64(payload, "revision", 0), ReadString(payload, "range", "auto"),
        ReadBool(payload, "forceSdr", false),
        ReadString(payload, "sourceTransfer", ""),
        ReadString(payload, "sourcePrimaries", ""))));
  } else if (op == "clock") {
    result->Success(Value(session->setClock(
        ReadInt64(payload, "positionUs", 0), ReadDouble(payload, "rate", 1.0),
        ReadBool(payload, "playing", false), ReadBool(payload, "buffering", false),
        timelineGen)));
  } else if (op == "subtitle") {
    std::vector<std::string> lines;
    const Value* linesVal = Find(payload, "lines");
    if (linesVal && std::holds_alternative<std::vector<Value>>(*linesVal)) {
      for (const auto& item : std::get<std::vector<Value>>(*linesVal)) {
        if (const auto s = StrOpt(&item); s.has_value()) {
          lines.push_back(*s);
        }
      }
    }
    const Map style = EmptyMapOrCopy(Find(payload, "style"));
    result->Success(Value(session->setSubtitle(
        ReadInt64(payload, "trackId", 0), ReadInt64(payload, "revision", 0),
        ReadString(payload, "owner", "nativeText"), lines, style,
        ReadBool(payload, "visible", true))));
  } else if (op == "danmaku") {
    std::vector<DanmakuItem> items;
    const Value* itemsVal = Find(payload, "items");
    if (itemsVal && std::holds_alternative<std::vector<Value>>(*itemsVal)) {
      const auto& rawItems = std::get<std::vector<Value>>(*itemsVal);
      items.reserve(rawItems.size());
      for (const auto& raw : rawItems) {
        const Map* itemMap = AsMap(raw);
        if (!itemMap) {
          continue;
        }
        const int64_t id = IntOpt(Find(*itemMap, "id")).value_or(-1);
        const int64_t startUs = IntOpt(Find(*itemMap, "startUs")).value_or(-1);
        const std::string text = ReadString(*itemMap, "text", "");
        const uint32_t argb = static_cast<uint32_t>(
            IntOpt(Find(*itemMap, "argb"), 0, 4294967295LL).value_or(0xFFFFFFFFLL));
        if (id < 0 || startUs < 0 || text.empty()) {
          continue;
        }
        DanmakuItem item;
        item.id = id;
        item.startUs = startUs;
        item.text = text;
        item.argb = argb;
        item.kind =
            DanmakuKindFromString(ReadString(*itemMap, "kind", "scroll"));
        items.push_back(std::move(item));
      }
    }
    result->Success(Value(session->appendDanmaku(
        ReadInt64(payload, "batchId", 0), ReadInt64(payload, "fromUs", 0),
        ReadInt64(payload, "toUs", 0), items, timelineGen)));
  } else if (op == "options") {
    OverlayOptions options;
    options.area = ReadDouble(payload, "area", 1.0);
    options.opacity = ReadDouble(payload, "opacity", 1.0);
    options.fontFamily = ReadString(
        payload, "font", ReadString(payload, "fontFamily", "PingFang SC"));
    options.fontSize = ReadDouble(payload, "fontSize", 20.0);
    options.durationUs = ReadInt64(payload, "durationUs", 10000000);
    options.staticDurationUs = ReadInt64(payload, "staticDurationUs", 5000000);
    options.visible = ReadBool(payload, "visible", true);
    result->Success(Value(session->setOverlayOptions(
        ReadInt64(payload, "revision", 0), options)));
  } else {
    result->Error("unsupportedVersion", op);
  }
}

void WindowsCompositionRegistry::HandleOverlayChannel(
    const flutter::MethodCall<Value>& call,
    std::unique_ptr<flutter::MethodResult<Value>> result) {
  if (GetCurrentThreadId() == mainThreadId_) {
    DrainMainThreadTasks();
  }
  const Map args = EmptyMapOrCopy(call.arguments());
  const Map payload = PayloadMap(args);
  const std::string hostId =
      StrOpt(Find(payload, "hostId"))
          .value_or(StrOpt(Find(args, "hostId")).value_or(std::string()));
  const std::string& method = call.method_name();

  if (method == "setOverlayFrame") {
    auto session = hostId.empty() ? nullptr : FindSession(hostId);
    if (session) {
      const Rect frame{ReadDouble(payload, "left", 0.0),
                       ReadDouble(payload, "top", 0.0),
                       ReadDouble(payload, "width", 0.0),
                       ReadDouble(payload, "height", 0.0)};
      session->updateOverlayFrame(frame);
    }
    result->Success(Value(AckMap("accepted")));
    return;
  }
  if (method == "setBlurPreviewEnabled") {
    auto session = hostId.empty() ? nullptr : FindSession(hostId);
    Map reply = AckMap("accepted");
    int64_t textureId = -1;
    if (session) {
      session->setBlurPreviewEnabled(ReadBool(payload, "enabled", false));
      const Map status = session->statusWire();
      textureId = ReadInt64(status, "blurPreviewTextureId", -1);
    }
    reply[Value("textureId")] = MakeInt(textureId);
    result->Success(Value(reply));
    return;
  }
  if (method == "getBlurPreviewTextureId") {
    auto session = hostId.empty() ? nullptr : FindSession(hostId);
    int64_t textureId = -1;
    if (session) {
      textureId =
          ReadInt64(session->statusWire(), "blurPreviewTextureId", -1);
    }
    Map reply;
    reply[Value("textureId")] = MakeInt(textureId);
    result->Success(Value(reply));
    return;
  }
  if (method == "getDiagnostics") {
    if (!hostId.empty()) {
      auto session = FindSession(hostId);
      Map diag = session ? session->diagnosticsMap() : Map{};
      int64_t pending = 0;
      {
        std::lock_guard<std::mutex> lock(mainTasksMutex_);
        pending = static_cast<int64_t>(mainTasks_.size());
      }
      diag[Value("mainTasksPending")] = MakeInt(pending);
      diag[Value("postTaskCalls")] = MakeInt(postTaskCalls_.load());
      diag[Value("postMsgAttempts")] = MakeInt(postMsgAttempts_.load());
      diag[Value("postMsgOk")] = MakeInt(postMsgOk_.load());
      diag[Value("lastPostError")] =
          MakeInt(static_cast<int64_t>(lastPostError_.load()));
      diag[Value("wndProcTaskMsgSeen")] =
          MakeInt(wndProcTaskMsgSeen_.load());
      diag[Value("drainCalls")] = MakeInt(drainCalls_.load());
      diag[Value("tasksExecuted")] = MakeInt(tasksExecuted_.load());
      diag[Value("viewLayeredColorKeyActive")] = Value(false);
      diag[Value("rootAccentActive")] = Value(rootAccentActive_);
      diag[Value("accentLastSetOk")] = Value(accentLastSetOk_);
      diag[Value("hostExStyle")] = MakeInt(static_cast<int64_t>(
          rootHwnd_ ? GetWindowLongW(rootHwnd_, GWL_EXSTYLE) : 0));
      diag[Value("viewExStyle")] = MakeInt(static_cast<int64_t>(
          viewHwnd_ ? GetWindowLongW(viewHwnd_, GWL_EXSTYLE) : 0));
      result->Success(Value(diag));
      return;
    }
    std::vector<std::shared_ptr<WindowsCompositionSession>> copy;
    {
      std::lock_guard<std::mutex> lock(sessionsMutex_);
      for (const auto& kv : sessions_) {
        copy.push_back(kv.second);
      }
    }
    Map all;
    for (const auto& session : copy) {
      Map diag = session->diagnosticsMap();
      const std::string key =
          StrOpt(Find(diag, "hostId")).value_or(std::string());
      all[Value(key)] = Value(diag);
    }
    result->Success(Value(all));
    return;
  }
  result->NotImplemented();
}

void WindowsCompositionRegistry::HandleNativePresentationChanged(
    const std::string& hostId,
    bool active) {
  if (GetCurrentThreadId() != mainThreadId_) {
    std::weak_ptr<WindowsCompositionRegistry> weak = weak_from_this();
    PostMainTask([weak, hostId, active]() {
      if (auto self = weak.lock()) {
        self->HandleNativePresentationChanged(hostId, active);
      }
    });
    return;
  }
  if (active) {
    nativePresentationHosts_.insert(hostId);
  } else {
    nativePresentationHosts_.erase(hostId);
  }
  if (!nativePresentationHosts_.empty()) {
    ApplyRootAccent(true);
  } else if (rootAccentActive_) {
    ApplyRootAccent(false);
  }
}

void WindowsCompositionRegistry::RefreshRootHwnd() {
  if (viewHwnd_) {
    HWND ga = ::GetAncestor(viewHwnd_, GA_ROOT);
    if (ga) {
      rootHwnd_ = ga;
    }
  }
}

void WindowsCompositionRegistry::ApplyRootAccent(bool transparent) {
  RefreshRootHwnd();
  // Never touch WS_EX_LAYERED or LWA_COLORKEY on host or FlutterView. The
  // Flutter window background is made genuinely transparent via DWM accent
  // (ACCENT_ENABLE_TRANSPARENTGRADIENT with alpha=0) plus backdrop none and
  // 1px bottom glass margins, so Flutter alpha=0 regions let the underlying
  // top-level popup show through while opaque UI/dialogs stay visible.
  if (transparent) {
    if (rootHwnd_) {
      if (!originalBackdropTypeSaved_) {
        DWORD bt = 0;
        if (SUCCEEDED(DwmGetWindowAttribute(
                rootHwnd_, 38 /* DWMWA_SYSTEMBACKDROP_TYPE */, &bt,
                sizeof(bt)))) {
          originalBackdropType_ = static_cast<int>(bt);
          originalBackdropTypeSaved_ = true;
        }
      }
      ApplyWindowAccentApi(rootHwnd_, 0 /* ACCENT_DISABLED */, 2);
      accentLastSetOk_ = ApplyWindowAccentApi(
          rootHwnd_, 2 /* ACCENT_ENABLE_TRANSPARENTGRADIENT */,
          2 /* ACCENT_FLAG_IGNORE_UPDATETIMESTAMP */);
      MARGINS margins{0, 0, 1, 0};
      DwmExtendFrameIntoClientArea(rootHwnd_, &margins);
      DWORD backdrop = 0;  // DWMSBT_NONE
      DwmSetWindowAttribute(rootHwnd_, 38 /* DWMWA_SYSTEMBACKDROP_TYPE */,
                            &backdrop, sizeof(backdrop));
      if (!originalCornerPrefSaved_) {
        DWORD cp = 0;
        if (SUCCEEDED(DwmGetWindowAttribute(
                rootHwnd_, 33 /* DWMWA_WINDOW_CORNER_PREFERENCE */, &cp,
                sizeof(cp)))) {
          originalCornerPref_ = static_cast<int>(cp);
          originalCornerPrefSaved_ = true;
        }
      }
      int roundCorner = 2;  // DWMWCP_ROUND
      DwmSetWindowAttribute(rootHwnd_, 33 /* DWMWA_WINDOW_CORNER_PREFERENCE */,
                            &roundCorner, sizeof(roundCorner));
      // Do not send SWP_FRAMECHANGED here: re-framing top-level non-client
      // metrics breaks the DWM glass/accent transparency on Flutter's window.
      RedrawWindow(rootHwnd_, nullptr, nullptr,
                   RDW_INVALIDATE | RDW_FRAME | RDW_NOCHILDREN);
      rootAccentActive_ = true;
    }
  } else {
    if (rootHwnd_) {
      accentLastSetOk_ =
          ApplyWindowAccentApi(rootHwnd_, 0 /* ACCENT_DISABLED */, 2);
      MARGINS margins{0, 0, 0, 0};
      DwmExtendFrameIntoClientArea(rootHwnd_, &margins);
      DWORD backdrop = static_cast<DWORD>(
          originalBackdropTypeSaved_ ? originalBackdropType_ : 0);
      DwmSetWindowAttribute(rootHwnd_, 38 /* DWMWA_SYSTEMBACKDROP_TYPE */,
                            &backdrop, sizeof(backdrop));
      if (originalCornerPrefSaved_) {
        int cp = originalCornerPref_;
        DwmSetWindowAttribute(rootHwnd_, 33 /* DWMWA_WINDOW_CORNER_PREFERENCE */,
                              &cp, sizeof(cp));
      }
      RedrawWindow(rootHwnd_, nullptr, nullptr,
                   RDW_INVALIDATE | RDW_FRAME | RDW_NOCHILDREN);
    }
    rootAccentActive_ = false;
  }
}

}  // namespace composition
}  // namespace media_kit_video
