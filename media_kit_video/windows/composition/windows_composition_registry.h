// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#ifndef MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_WINDOWS_COMPOSITION_REGISTRY_H_
#define MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_WINDOWS_COMPOSITION_REGISTRY_H_

#include <flutter/event_channel.h>
#include <flutter/event_stream_handler.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>

#include <Windows.h>

#include <atomic>
#include <cstdint>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "windows_composition_session.h"

namespace media_kit_video {
namespace composition {

class WindowsCompositionRegistry
    : public std::enable_shared_from_this<WindowsCompositionRegistry> {
 public:
  explicit WindowsCompositionRegistry(
      flutter::PluginRegistrarWindows* registrar);
  ~WindowsCompositionRegistry();

  WindowsCompositionRegistry(const WindowsCompositionRegistry&) = delete;
  WindowsCompositionRegistry& operator=(const WindowsCompositionRegistry&) =
      delete;

  // Must be called once after creation via std::make_shared.
  void RegisterChannels();

  int64_t lastEventSeqForHost(const std::string& hostId) const;

  // Thread-safe event intake. Enqueues envelopes and drains strictly in FIFO
  // order on the main thread so eventSeq delivery never reorders.
  void EnqueueEvent(const std::string& hostId,
                    int64_t bindingId,
                    int64_t outputEpoch,
                    int64_t mediaGen,
                    int64_t timelineGen,
                    const std::string& eventName,
                    const Map& payload);

  void PostMainTask(std::function<void()> task);

 private:
  class OverlayEventStreamHandler
      : public flutter::StreamHandler<Value> {
   public:
    explicit OverlayEventStreamHandler(
        std::weak_ptr<WindowsCompositionRegistry> owner)
        : owner_(std::move(owner)) {}

   protected:
    std::unique_ptr<flutter::StreamHandlerError<Value>> OnListenInternal(
        const Value* arguments,
        std::unique_ptr<flutter::EventSink<Value>>&& events) override;

    std::unique_ptr<flutter::StreamHandlerError<Value>> OnCancelInternal(
        const Value* arguments) override;

   private:
    std::weak_ptr<WindowsCompositionRegistry> owner_;
  };

  void EnsurePerHostChannel(const std::string& hostId);
  void HandleMethodCall(
      std::optional<std::string> channelHostId,
      const flutter::MethodCall<Value>& call,
      std::unique_ptr<flutter::MethodResult<Value>> result);

  void HandlePrepare(const std::string& hostId,
                     const Map& dict,
                     std::unique_ptr<flutter::MethodResult<Value>>& result);
  void HandleSnapshot(const std::string& hostId,
                      const Map& dict,
                      std::unique_ptr<flutter::MethodResult<Value>>& result);
  void HandleDetach(const std::string& hostId,
                    std::unique_ptr<flutter::MethodResult<Value>>& result);
  void HandleCancelPrepare(
      const std::string& hostId,
      const Map& dict,
      std::unique_ptr<flutter::MethodResult<Value>>& result);
  void HandleSessionCommand(
      const std::string& hostId,
      const std::string& op,
      const Map& dict,
      std::unique_ptr<flutter::MethodResult<Value>>& result);
  void HandleOverlayChannel(
      const flutter::MethodCall<Value>& call,
      std::unique_ptr<flutter::MethodResult<Value>> result);

  void OnListen(std::unique_ptr<flutter::EventSink<Value>> events);
  void OnCancel();
  void DrainEventQueue();
  void DrainMainThreadTasks();
  void EnsureTaskWindow();
  static LRESULT CALLBACK TaskWindowProc(HWND hwnd,
                                         UINT message,
                                         WPARAM wparam,
                                         LPARAM lparam);
  std::optional<LRESULT> HandleWindowProc(HWND hwnd,
                                          UINT message,
                                          WPARAM wparam,
                                          LPARAM lparam);

  std::shared_ptr<WindowsCompositionSession> FindSession(
      const std::string& hostId) const;
  void RemoveSessionFromMaps(const std::string& hostId,
                             const WindowsCompositionSession* expected);
  void HandleNativePresentationChanged(const std::string& hostId, bool active);
  void ApplyRootAccent(bool transparent);
  void RefreshRootHwnd();

  flutter::PluginRegistrarWindows* registrar_;
  HWND rootHwnd_ = nullptr;
  HWND viewHwnd_ = nullptr;
  DWORD mainThreadId_ = 0;

  std::shared_ptr<flutter::MethodChannel<Value>> sharedCommandChannel_;
  std::map<std::string, std::shared_ptr<flutter::MethodChannel<Value>>>
      perHostChannels_;
  std::unique_ptr<flutter::EventChannel<Value>> eventChannel_;
  std::unique_ptr<flutter::MethodChannel<Value>> overlayChannel_;

  mutable std::mutex sessionsMutex_;
  std::map<std::string, std::shared_ptr<WindowsCompositionSession>> sessions_;
  std::unordered_map<int64_t, std::string> coreOwners_;
  int64_t bindingCounter_ = 0;
  int64_t outputEpochCounter_ = 0;

  mutable std::mutex eventMutex_;
  std::shared_ptr<flutter::EventSink<Value>> eventSink_;
  std::deque<Map> eventQueue_;
  std::map<std::string, int64_t> eventSeqByHost_;
  std::map<std::string, Map> lastStatusPayloadByHost_;
  bool eventDrainScheduled_ = false;

  std::mutex mainTasksMutex_;
  std::deque<std::function<void()>> mainTasks_;
  bool mainTaskMessagePosted_ = false;
  bool drainingMainTasks_ = false;
  std::atomic<int64_t> postTaskCalls_{0};
  std::atomic<int64_t> postMsgAttempts_{0};
  std::atomic<int64_t> postMsgOk_{0};
  std::atomic<uint32_t> lastPostError_{0};
  std::atomic<int64_t> wndProcTaskMsgSeen_{0};
  std::atomic<int64_t> drainCalls_{0};
  std::atomic<int64_t> tasksExecuted_{0};

  int windowProcDelegateId_ = -1;
  HWND taskHwnd_ = nullptr;
  static constexpr UINT kCompositionTaskMessage = WM_APP + 911;
  static constexpr UINT kTaskWindowDestroyMessage = WM_APP + 912;

  // Main thread only.
  std::unordered_set<std::string> nativePresentationHosts_;
  bool rootAccentActive_ = false;
  bool accentLastSetOk_ = false;
  int originalBackdropType_ = 0;
  bool originalBackdropTypeSaved_ = false;
  int originalCornerPref_ = 0;
  bool originalCornerPrefSaved_ = false;
  std::atomic<bool> destroyed_{false};
};

}  // namespace composition
}  // namespace media_kit_video

#endif  // MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_WINDOWS_COMPOSITION_REGISTRY_H_
