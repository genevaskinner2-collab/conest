#ifndef RUNNER_NETWORK_COST_H_
#define RUNNER_NETWORK_COST_H_

#include <windows.h>
#include <netlistmgr.h>
#include <ocidl.h>

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <memory>
#include <mutex>
#include <new>

// The Network List Manager can report a change of cost without a change of
// adapter. Request the machine-wide cost only. Never collect destinations,
// network names or plan details. All COM calls run off the window thread.
class WindowsNetworkCost final : public INetworkCostManagerEvents {
 public:
  static constexpr UINT kMessage = WM_APP + 4;
  enum class Event { kNone, kChanged, kResult };

  struct Stop {
    void operator()(WindowsNetworkCost* listener) const {
      {
        std::lock_guard<std::mutex> lock(listener->mutex_);
        listener->window_ = nullptr;
      }
      listener->wake_.notify_one();
      listener->Release();
    }
  };
  using Owner = std::unique_ptr<WindowsNetworkCost, Stop>;

  static Owner Start(HWND window) {
    Owner listener(new (std::nothrow) WindowsNetworkCost(window));
    if (!listener) return {};
    // The worker has no Flutter pointers. It retires its own COM resources
    // after stop, even if a platform request outlives the window.
    listener->AddRef();
    if (!QueueUserWorkItem(Run, listener.get(), WT_EXECUTELONGFUNCTION)) {
      listener->Release();
      return {};
    }
    return listener;
  }

  void Read() {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      ++revision_;
      ready_ = false;
      requested_ = true;
    }
    wake_.notify_one();
  }

  void Invalidate() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!window_) return;
    ++revision_;
    requested_ = ready_ = false;
    changed_ = true;
    Notify();
  }

  // The message is only a wakeup. A queued reply cannot carry an old price
  // through an invalidation, a newer read, or HWND reuse.
  Event Take(DWORD* value) {
    std::lock_guard<std::mutex> lock(mutex_);
    posted_ = false;
    if (changed_) {
      changed_ = false;
      return Event::kChanged;
    }
    if (!ready_) return Event::kNone;
    ready_ = false;
    *value = cost_;
    return Event::kResult;
  }

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void** result) override {
    if (!result) return E_POINTER;
    *result = nullptr;
    if (id != __uuidof(IUnknown) &&
        id != __uuidof(INetworkCostManagerEvents)) {
      return E_NOINTERFACE;
    }
    *result = static_cast<INetworkCostManagerEvents*>(this);
    AddRef();
    return S_OK;
  }

  ULONG STDMETHODCALLTYPE AddRef() override { return ++refs_; }

  ULONG STDMETHODCALLTYPE Release() override {
    const ULONG refs = --refs_;
    if (!refs) delete this;
    return refs;
  }

  HRESULT STDMETHODCALLTYPE CostChanged(DWORD, NLM_SOCKADDR*) override {
    Invalidate();
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DataPlanStatusChanged(NLM_SOCKADDR*) override {
    Invalidate();
    return S_OK;
  }

 private:
  explicit WindowsNetworkCost(HWND window) : window_(window) {}

  void Notify() {
    if (!posted_) posted_ = PostMessageW(window_, kMessage, 0, 0) != FALSE;
  }

  static DWORD WINAPI Run(void* context) {
    auto* listener = static_cast<WindowsNetworkCost*>(context);
    const bool initialized =
        SUCCEEDED(CoInitializeEx(nullptr, COINIT_MULTITHREADED));
    listener->Serve(initialized);
    if (initialized) CoUninitialize();
    listener->Release();
    return 0;
  }

  // Grant an unrestricted reading only once notifications are subscribed.
  // Unknown is safe on older systems and while the service is unavailable.
  bool Subscribe() {
    if (FAILED(CoCreateInstance(__uuidof(NetworkListManager), nullptr,
                                CLSCTX_ALL, __uuidof(INetworkCostManager),
                                reinterpret_cast<void**>(&manager_)))) {
      return false;
    }
    IConnectionPointContainer* container = nullptr;
    if (FAILED(manager_->QueryInterface(
            __uuidof(IConnectionPointContainer),
            reinterpret_cast<void**>(&container)))) {
      return false;
    }
    const HRESULT hr = container->FindConnectionPoint(
        __uuidof(INetworkCostManagerEvents), &connection_);
    container->Release();
    if (FAILED(hr)) return false;
    return connection_->Advise(this, &cookie_) == S_OK;
  }

  void Disconnect() {
    if (connection_) {
      if (subscribed_) connection_->Unadvise(cookie_);
      connection_->Release();
      connection_ = nullptr;
    }
    if (manager_) {
      manager_->Release();
      manager_ = nullptr;
    }
    subscribed_ = false;
  }

  void Serve(bool initialized) {
    for (;;) {
      std::unique_lock<std::mutex> lock(mutex_);
      wake_.wait(lock, [this] { return !window_ || requested_; });
      if (!window_) break;
      const uint64_t revision = revision_;
      requested_ = false;
      lock.unlock();

      DWORD value = NLM_CONNECTION_COST_UNKNOWN;
      if (initialized && !subscribed_) subscribed_ = Subscribe();
      if (!subscribed_ || manager_->GetCost(&value, nullptr) != S_OK) {
        value = NLM_CONNECTION_COST_UNKNOWN;
        Disconnect();
      }

      lock.lock();
      if (!window_ || changed_ || revision != revision_) continue;
      cost_ = value;
      ready_ = true;
      Notify();
    }
    Disconnect();
  }

  std::atomic<ULONG> refs_{1};
  std::mutex mutex_;
  std::condition_variable wake_;
  HWND window_;
  uint64_t revision_ = 0;
  bool requested_ = false;
  bool ready_ = false;
  bool changed_ = false;
  bool posted_ = false;
  DWORD cost_ = NLM_CONNECTION_COST_UNKNOWN;

  // Worker only.
  INetworkCostManager* manager_ = nullptr;
  IConnectionPoint* connection_ = nullptr;
  DWORD cookie_ = 0;
  bool subscribed_ = false;
};

#endif  // RUNNER_NETWORK_COST_H_
