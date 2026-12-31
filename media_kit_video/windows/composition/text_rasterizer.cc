// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#include "text_rasterizer.h"

#include <Windows.h>
#include <algorithm>
#include <cmath>
#include <cstring>
#include <sstream>

#include "composition_wire.h"

namespace media_kit_video {
namespace composition {

namespace {

constexpr size_t kMaxTextureEntries = 2048;
constexpr size_t kMaxTextureBytes = 192u * 1024u * 1024u;
constexpr size_t kMaxWidthMeasurements = 16384;
constexpr double kDanmakuStrokeDips = 1.5;
constexpr double kPaddingDips = 2.0;

class GlyphRunRenderer : public IDWriteTextRenderer {
 public:
  GlyphRunRenderer(IDWriteBitmapRenderTarget* target,
                   IDWriteRenderingParams* renderingParams,
                   float offsetX,
                   float offsetY,
                   COLORREF color)
      : target_(target),
        renderingParams_(renderingParams),
        offsetX_(offsetX),
        offsetY_(offsetY),
        color_(color),
        refCount_(1) {}

  virtual ~GlyphRunRenderer() = default;

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid,
                                           void** ppvObject) override {
    if (ppvObject == nullptr) {
      return E_POINTER;
    }
    if (riid == __uuidof(IUnknown) || riid == __uuidof(IDWriteTextRenderer)) {
      *ppvObject = static_cast<IDWriteTextRenderer*>(this);
      AddRef();
      return S_OK;
    }
    *ppvObject = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override { return ++refCount_; }

  ULONG STDMETHODCALLTYPE Release() override {
    const ULONG result = --refCount_;
    if (result == 0) {
      delete this;
    }
    return result;
  }

  HRESULT STDMETHODCALLTYPE IsPixelSnappingDisabled(
      void* clientDrawingContext,
      BOOL* isDisabled) override {
    (void)clientDrawingContext;
    if (!isDisabled) return E_POINTER;
    *isDisabled = TRUE;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE GetCurrentTransform(
      void* clientDrawingContext,
      DWRITE_MATRIX* transform) override {
    (void)clientDrawingContext;
    if (!transform) return E_POINTER;
    const DWRITE_MATRIX identity = {1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f};
    *transform = identity;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE GetPixelsPerDip(void* clientDrawingContext,
                                            FLOAT* pixelsPerDip) override {
    (void)clientDrawingContext;
    if (!pixelsPerDip) return E_POINTER;
    *pixelsPerDip = 1.0f;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DrawGlyphRun(
      void* clientDrawingContext,
      FLOAT baselineOriginX,
      FLOAT baselineOriginY,
      DWRITE_MEASURING_MODE measuringMode,
      const DWRITE_GLYPH_RUN* glyphRun,
      const DWRITE_GLYPH_RUN_DESCRIPTION* glyphRunDescription,
      IUnknown* clientDrawingEffect) override {
    (void)clientDrawingContext;
    (void)measuringMode;
    (void)glyphRunDescription;
    (void)clientDrawingEffect;
    if (glyphRun == nullptr) {
      return S_OK;
    }
    RECT blackBox = {};
    return target_->DrawGlyphRun(baselineOriginX + offsetX_,
                                 baselineOriginY + offsetY_,
                                 DWRITE_MEASURING_MODE_NATURAL, glyphRun,
                                 renderingParams_, color_, &blackBox);
  }

  HRESULT STDMETHODCALLTYPE DrawUnderline(void* clientDrawingContext,
                                         FLOAT baselineOriginX,
                                         FLOAT baselineOriginY,
                                         const DWRITE_UNDERLINE* underline,
                                         IUnknown* clientDrawingEffect) override {
    (void)clientDrawingContext;
    (void)baselineOriginX;
    (void)baselineOriginY;
    (void)underline;
    (void)clientDrawingEffect;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DrawStrikethrough(
      void* clientDrawingContext,
      FLOAT baselineOriginX,
      FLOAT baselineOriginY,
      const DWRITE_STRIKETHROUGH* strikethrough,
      IUnknown* clientDrawingEffect) override {
    (void)clientDrawingContext;
    (void)baselineOriginX;
    (void)baselineOriginY;
    (void)strikethrough;
    (void)clientDrawingEffect;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DrawInlineObject(
      void* clientDrawingContext,
      FLOAT originX,
      FLOAT originY,
      IDWriteInlineObject* inlineObject,
      BOOL isSideways,
      BOOL isRightToLeft,
      IUnknown* clientDrawingEffect) override {
    (void)clientDrawingContext;
    (void)originX;
    (void)originY;
    (void)inlineObject;
    (void)isSideways;
    (void)isRightToLeft;
    (void)clientDrawingEffect;
    return S_OK;
  }

 private:
  IDWriteBitmapRenderTarget* target_;
  IDWriteRenderingParams* renderingParams_;
  float offsetX_;
  float offsetY_;
  COLORREF color_;
  ULONG refCount_;
};

struct DibScope {
  uint32_t width = 0;
  uint32_t height = 0;
  uint32_t stride = 0;
  bool bottomUp = false;
  void* bits = nullptr;
  Microsoft::WRL::ComPtr<IDWriteBitmapRenderTarget> target;
  Microsoft::WRL::ComPtr<IDWriteRenderingParams> renderingParams;

  bool Init(uint32_t w, uint32_t h, IDWriteFactory* factory) {
    width = w;
    height = h;
    if (!factory) return false;
    Microsoft::WRL::ComPtr<IDWriteGdiInterop> gdiInterop;
    if (FAILED(factory->GetGdiInterop(&gdiInterop)) || !gdiInterop) {
      return false;
    }
    if (FAILED(gdiInterop->CreateBitmapRenderTarget(nullptr, w, h, &target)) ||
        !target) {
      return false;
    }
    target->SetPixelsPerDip(1.0f);
    Microsoft::WRL::ComPtr<IDWriteBitmapRenderTarget1> target1;
    if (SUCCEEDED(target.As(&target1)) && target1) {
      target1->SetTextAntialiasMode(DWRITE_TEXT_ANTIALIAS_MODE_GRAYSCALE);
    }
    if (FAILED(factory->CreateCustomRenderingParams(
            2.2f, 0.0f, 0.0f, DWRITE_PIXEL_GEOMETRY_FLAT,
            DWRITE_RENDERING_MODE_DEFAULT, &renderingParams))) {
      return false;
    }
    HDC dc = target->GetMemoryDC();
    if (!dc) return false;
    HBITMAP bitmap = static_cast<HBITMAP>(GetCurrentObject(dc, OBJ_BITMAP));
    if (!bitmap) return false;
    DIBSECTION ds = {};
    if (GetObjectW(bitmap, static_cast<int>(sizeof(ds)), &ds) !=
            static_cast<int>(sizeof(ds)) ||
        !ds.dsBm.bmBits ||
        ds.dsBm.bmWidthBytes < static_cast<LONG>(w * 4u)) {
      return false;
    }
    bits = ds.dsBm.bmBits;
    stride = ds.dsBm.bmWidthBytes;
    bottomUp = ds.dsBmih.biHeight > 0;
    Clear();
    return true;
  }

  uint8_t* row(uint32_t y) {
    // DirectWrite bitmap render target memory rows are top-down in this DIB.
    const uint32_t physicalY = bottomUp ? y : (height - 1u - y);
    return static_cast<uint8_t*>(bits) + static_cast<size_t>(physicalY) * stride;
  }

  void Clear() {
    if (bits && width > 0 && height > 0 && stride > 0) {
      for (uint32_t y = 0; y < height; ++y) {
        std::memset(row(y), 0, static_cast<size_t>(width) * 4u);
      }
    }
  }
};

uint8_t PremulByte(double value) {
  const double clamped = std::max(0.0, std::min(255.0, std::round(value)));
  return static_cast<uint8_t>(clamped);
}

}  // namespace

TextRasterizer::TextRasterizer() = default;

TextRasterizer::~TextRasterizer() = default;

void TextRasterizer::Initialize(ID3D11Device* device) {
  device_ = device;
  if (!dwriteFactory_) {
    DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory),
                        reinterpret_cast<IUnknown**>(dwriteFactory_.GetAddressOf()));
    if (dwriteFactory_) {
      dwriteFactory_->GetSystemFontCollection(&systemFonts_);
    }
  }
}

std::wstring TextRasterizer::ResolveFamily(const std::string& family) {
  auto it = resolvedFamilies_.find(family);
  if (it != resolvedFamilies_.end()) {
    return it->second;
  }
  std::wstring resolved = ResolveFontFamilyName(family);
  if (systemFonts_) {
    UINT32 index = 0;
    BOOL exists = FALSE;
    if (FAILED(systemFonts_->FindFamilyName(resolved.c_str(), &index, &exists)) ||
        !exists) {
      resolved = L"Microsoft YaHei";
      if (FAILED(systemFonts_->FindFamilyName(resolved.c_str(), &index, &exists)) ||
          !exists) {
        resolved = L"Segoe UI";
      }
    }
  }
  if (resolvedFamilies_.size() > 64) {
    resolvedFamilies_.clear();
  }
  resolvedFamilies_[family] = resolved;
  return resolved;
}

Microsoft::WRL::ComPtr<IDWriteTextFormat> TextRasterizer::GetDanmakuFormat(
    const std::wstring& family,
    double fontSize) {
  const std::wstring key = family + L"|" + std::to_wstring(fontSize);
  auto it = formats_.find(Utf8FromWString(key));
  if (it != formats_.end()) {
    return it->second;
  }
  Microsoft::WRL::ComPtr<IDWriteTextFormat> format;
  if (dwriteFactory_) {
    dwriteFactory_->CreateTextFormat(
        family.c_str(), nullptr, DWRITE_FONT_WEIGHT_SEMI_BOLD,
        DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL,
        static_cast<FLOAT>(fontSize), L"en-US", &format);
  }
  if (formats_.size() > 64) {
    formats_.clear();
  }
  formats_[Utf8FromWString(key)] = format;
  return format;
}

double TextRasterizer::MeasureGlyphHeight(const std::wstring& family,
                                         double fontSize) {
  const std::string cacheKey = Utf8FromWString(family) + "|" +
                               std::to_string(fontSize) + "|glyph";
  auto cached = glyphHeightCache_.find(cacheKey);
  if (cached != glyphHeightCache_.end()) {
    return cached->second;
  }
  double height = fontSize * 1.35;
  if (dwriteFactory_) {
    auto format = GetDanmakuFormat(family, fontSize);
    if (format) {
      format->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
      Microsoft::WRL::ComPtr<IDWriteTextLayout> layout;
      const std::wstring ref = L"\u5F39";
      if (SUCCEEDED(dwriteFactory_->CreateTextLayout(
              ref.c_str(), static_cast<UINT32>(ref.size()), format.Get(),
              10000.0f, 10000.0f, &layout)) &&
          layout) {
        DWRITE_TEXT_METRICS metrics = {};
        if (SUCCEEDED(layout->GetMetrics(&metrics)) && metrics.height > 0) {
          height = static_cast<double>(metrics.height);
        }
      }
    }
  }
  if (glyphHeightCache_.size() > 256) {
    glyphHeightCache_.clear();
  }
  glyphHeightCache_[cacheKey] = height;
  return height;
}

void TextRasterizer::MeasureDanmaku(const std::string& text,
                                   const std::string& family,
                                   double fontSize,
                                   double* outWidth,
                                   double* outHeight) {
  std::lock_guard<std::mutex> lock(mutex_);
  const double size = std::max(1.0, fontSize);
  if (outHeight) {
    *outHeight = MeasureGlyphHeight(ResolveFamily(family), size);
  }
  if (!outWidth) {
    return;
  }
  *outWidth = MeasureWidthUnlocked(text, ResolveFamily(family), size);
}

double TextRasterizer::MeasureWidthUnlocked(const std::string& text,
                                           const std::wstring& familyW,
                                           double size) {
  const std::string cacheKey =
      Utf8FromWString(familyW) + "|" + std::to_string(size) + "|" + text;
  auto cached = widthCache_.find(cacheKey);
  if (cached != widthCache_.end()) {
    return cached->second;
  }
  double width = 0;
  if (dwriteFactory_) {
    auto format = GetDanmakuFormat(familyW, size);
    const std::wstring textW = WStringFromUtf8(text);
    if (format && !textW.empty()) {
      Microsoft::WRL::ComPtr<IDWriteTextLayout> layout;
      if (SUCCEEDED(dwriteFactory_->CreateTextLayout(
              textW.c_str(), static_cast<UINT32>(textW.size()), format.Get(),
              1000000.0f, 100000.0f, &layout)) &&
          layout) {
        layout->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
        layout->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_LEADING);
        DWRITE_TEXT_METRICS metrics = {};
        if (SUCCEEDED(layout->GetMetrics(&metrics))) {
          width = static_cast<double>(
              std::max(metrics.width, metrics.widthIncludingTrailingWhitespace));
        }
      }
    }
  }
  if (widthCache_.size() >= kMaxWidthMeasurements) {
    size_t toErase = kMaxWidthMeasurements / 4;
    auto it = widthCache_.begin();
    while (it != widthCache_.end() && toErase > 0) {
      it = widthCache_.erase(it);
      --toErase;
    }
  }
  widthCache_[cacheKey] = width;
  return width;
}

bool TextRasterizer::RasterizeTextLayout(IDWriteTextLayout* layout,
                                        double originXDips,
                                        double originYDips,
                                        double scale,
                                        double widthPt,
                                        double heightPt,
                                        uint32_t fillArgb,
                                        double strokeRadiusDips,
                                        double strokeAlpha,
                                        std::vector<uint8_t>* outPremulBgra) {
  if (!layout || !dwriteFactory_) {
    return false;
  }
  const double s = scale > 0 ? scale : 1.0;
  const uint32_t pixelW =
      std::max(1u, static_cast<uint32_t>(std::ceil(widthPt * s)));
  const uint32_t pixelH =
      std::max(1u, static_cast<uint32_t>(std::ceil(heightPt * s)));
  if (pixelW > 32768u || pixelH > 16384u) {
    return false;
  }

  DibScope dib;
  if (!dib.Init(pixelW, pixelH, dwriteFactory_.Get())) {
    return false;
  }

  const float originX = static_cast<float>(originXDips * s);
  const float originY = static_cast<float>(originYDips * s);
  const double radiusPx = std::max(1.0, strokeRadiusDips * s);

  std::vector<std::pair<float, float>> offsets;
  const int ir = static_cast<int>(std::ceil(radiusPx));
  for (int dy = -ir; dy <= ir; ++dy) {
    for (int dx = -ir; dx <= ir; ++dx) {
      if (dx == 0 && dy == 0) {
        continue;
      }
      const double distSq = static_cast<double>(dx * dx + dy * dy);
      if (distSq <= radiusPx * radiusPx) {
        offsets.emplace_back(static_cast<float>(dx), static_cast<float>(dy));
      }
    }
  }

  const size_t pixelCount = static_cast<size_t>(pixelW) * pixelH;
  std::vector<uint8_t> strokeMask(pixelCount, 0);
  std::vector<uint8_t> fillMask(pixelCount, 0);

  // Pass 1: stroke outline coverage mask (grayscale coverage on transparent).
  {
    for (const auto& off : offsets) {
      GlyphRunRenderer renderer(dib.target.Get(), dib.renderingParams.Get(),
                                off.first, off.second, RGB(255, 255, 255));
      layout->Draw(nullptr, &renderer, originX, originY);
    }
    for (uint32_t y = 0; y < pixelH; ++y) {
      const uint8_t* src = dib.row(y);
      uint8_t* dst = strokeMask.data() + static_cast<size_t>(y) * pixelW;
      for (uint32_t x = 0; x < pixelW; ++x) {
        dst[x] = src[x * 4];
      }
    }
  }

  // Pass 2: coverage mask of the centered fill glyphs.
  dib.Clear();
  {
    GlyphRunRenderer fillRenderer(dib.target.Get(), dib.renderingParams.Get(),
                                  0.0f, 0.0f, RGB(255, 255, 255));
    layout->Draw(nullptr, &fillRenderer, originX, originY);
  }
  {
    for (uint32_t y = 0; y < pixelH; ++y) {
      const uint8_t* src = dib.row(y);
      uint8_t* dst = fillMask.data() + static_cast<size_t>(y) * pixelW;
      for (uint32_t x = 0; x < pixelW; ++x) {
        dst[x] = src[x * 4];
      }
    }
  }

  const double fillAlpha = static_cast<double>((fillArgb >> 24) & 0xFFu) / 255.0;
  const double fr = static_cast<double>((fillArgb >> 16) & 0xFFu);
  const double fg = static_cast<double>((fillArgb >> 8) & 0xFFu);
  const double fb = static_cast<double>(fillArgb & 0xFFu);

  outPremulBgra->resize(pixelCount * 4u);
  auto* dst = outPremulBgra->data();
  for (size_t i = 0; i < pixelCount; ++i) {
    const double fA = (static_cast<double>(fillMask[i]) / 255.0) * fillAlpha;
    const double sA = (static_cast<double>(strokeMask[i]) / 255.0) * strokeAlpha;
    const double outA = fA + sA * (1.0 - fA);
    // Stroke color is pure black (premultiplied RGB = 0), so compositing the
    // fill over the black stroke only leaves fill's premultiplied RGB terms.
    dst[i * 4 + 0] = PremulByte(fb * fA);
    dst[i * 4 + 1] = PremulByte(fg * fA);
    dst[i * 4 + 2] = PremulByte(fr * fA);
    dst[i * 4 + 3] = PremulByte(outA * 255.0);
  }
  return true;
}

std::shared_ptr<TextRasterizer::CachedTexture> TextRasterizer::UploadTexture(
    ID3D11Device* device,
    const std::vector<uint8_t>& bgra,
    uint32_t pixelWidth,
    uint32_t pixelHeight,
    double widthPt,
    double heightPt) {
  if (!device || bgra.empty()) {
    return nullptr;
  }
  auto result = std::make_shared<CachedTexture>();
  D3D11_TEXTURE2D_DESC desc = {};
  desc.Width = pixelWidth;
  desc.Height = pixelHeight;
  desc.MipLevels = 1;
  desc.ArraySize = 1;
  desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  desc.SampleDesc.Count = 1;
  desc.Usage = D3D11_USAGE_DEFAULT;
  desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;

  D3D11_SUBRESOURCE_DATA initData = {};
  initData.pSysMem = bgra.data();
  initData.SysMemPitch = pixelWidth * 4u;
  initData.SysMemSlicePitch = 0;

  if (FAILED(device->CreateTexture2D(
          &desc, &initData, result->texture.ReleaseAndGetAddressOf()))) {
    return nullptr;
  }
  if (FAILED(device->CreateShaderResourceView(
          result->texture.Get(), nullptr, result->srv.ReleaseAndGetAddressOf()))) {
    return nullptr;
  }
  result->widthPt = widthPt;
  result->heightPt = heightPt;
  result->costBytes = static_cast<size_t>(pixelWidth) * pixelHeight * 4u;
  return result;
}

void TextRasterizer::TouchEntryLocked(const std::string& key,
                                      CacheEntry& entry) {
  lruList_.erase(entry.lruIt);
  lruList_.push_front(key);
  entry.lruIt = lruList_.begin();
}

void TextRasterizer::PruneCacheLocked(size_t incomingCost) {
  while (!lruList_.empty() &&
         (cacheMap_.size() > kMaxTextureEntries ||
          cacheBytes_ + incomingCost > kMaxTextureBytes)) {
    const std::string& oldestKey = lruList_.back();
    auto it = cacheMap_.find(oldestKey);
    if (it != cacheMap_.end()) {
      cacheBytes_ -= it->second.value->costBytes;
      cacheMap_.erase(it);
    }
    lruList_.pop_back();
  }
}

TextTextureHandle TextRasterizer::GetDanmakuTexture(const std::string& text,
                                                    uint32_t argb,
                                                    const std::string& family,
                                                    double fontSize,
                                                    double scale) {
  std::lock_guard<std::mutex> lock(mutex_);
  if (!device_) {
    return {};
  }
  const double s = scale > 0 ? scale : 1.0;
  const double size = std::max(1.0, fontSize);
  const std::wstring familyW = ResolveFamily(family);
  const double glyphHeight = MeasureGlyphHeight(familyW, size);
  const double textWidth = MeasureWidthUnlocked(text, familyW, size);

  const double widthPt =
      std::max(1.0, std::min(8192.0, std::ceil(textWidth + kPaddingDips * 2)));
  const double heightPt = std::max(1.0, std::ceil(glyphHeight + kPaddingDips * 2));

  std::wstringstream keyBuilder;
  keyBuilder << familyW << L"|" << size << L"|" << s << L"|" << argb << L"|"
             << WStringFromUtf8(text);
  const std::string key = Utf8FromWString(keyBuilder.str());

  auto it = cacheMap_.find(key);
  if (it != cacheMap_.end()) {
    TouchEntryLocked(key, it->second);
    TextTextureHandle handle;
    handle.srv = it->second.value->srv;
    handle.widthPt = it->second.value->widthPt;
    handle.heightPt = it->second.value->heightPt;
    return handle;
  }

  // Layout lives in bitmap pixel space (1 DIP == 1 pixel on IDWriteBitmapRenderTarget),
  // so the glyph size must be scaled by s to match widthPt*s / origin*s.
  auto format = GetDanmakuFormat(familyW, size * s);
  const std::wstring textW = WStringFromUtf8(text);
  if (!format || textW.empty()) {
    return {};
  }
  Microsoft::WRL::ComPtr<IDWriteTextLayout> layout;
  if (FAILED(dwriteFactory_->CreateTextLayout(
          textW.c_str(), static_cast<UINT32>(textW.size()), format.Get(),
          static_cast<FLOAT>(widthPt * s), 100000.0f, &layout)) ||
      !layout) {
    return {};
  }
  layout->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
  layout->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_LEADING);

  std::vector<uint8_t> bgra;
  if (!RasterizeTextLayout(layout.Get(), kPaddingDips, kPaddingDips, s, widthPt,
                           heightPt, argb, kDanmakuStrokeDips * 0.5, 1.0,
                           &bgra)) {
    return {};
  }
  const uint32_t pixelW =
      std::max(1u, static_cast<uint32_t>(std::ceil(widthPt * s)));
  const uint32_t pixelH =
      std::max(1u, static_cast<uint32_t>(std::ceil(heightPt * s)));
  auto uploaded = UploadTexture(device_.Get(), bgra, pixelW, pixelH, widthPt,
                                heightPt);
  if (!uploaded) {
    return {};
  }

  PruneCacheLocked(uploaded->costBytes);
  const std::string listKey = key;
  lruList_.push_front(listKey);
  CacheEntry entry;
  entry.value = uploaded;
  entry.lruIt = lruList_.begin();
  cacheBytes_ += uploaded->costBytes;
  cacheMap_[key] = entry;

  TextTextureHandle handle;
  handle.srv = uploaded->srv;
  handle.widthPt = uploaded->widthPt;
  handle.heightPt = uploaded->heightPt;
  return handle;
}

bool TextRasterizer::GetSubtitleTexture(const SubtitleSnapshot& snapshot,
                                        double areaW,
                                        double areaH,
                                        const Rect& visibleRect,
                                        double scale,
                                        TextTextureHandle* outTexture,
                                        Rect* outRect) {
  std::lock_guard<std::mutex> lock(mutex_);
  if (!device_ || !snapshot.visible || snapshot.owner != "nativeText" ||
      snapshot.lines.empty() || !outTexture || !outRect) {
    subtitleKey_.clear();
    return false;
  }
  const bool useVisibleRect = visibleRect.width > 1.0 && visibleRect.height > 1.0;
  const double videoLeft = useVisibleRect ? visibleRect.minX() : 0.0;
  const double videoWidth = useVisibleRect ? visibleRect.width : areaW;
  const double videoBottomFromTop = useVisibleRect ? visibleRect.maxY() : areaH;
  const double topBarHeight = useVisibleRect ? std::max(0.0, visibleRect.minY()) : 0.0;
  const double horizontalInset = snapshot.horizontalInset;
  const double bottomInset = std::max(snapshot.bottomInset, topBarHeight);
  const double availableWidth = std::max(10.0, videoWidth - horizontalInset * 2);
  const double fontSize = std::max(1.0, snapshot.fontSize);
  const double s = scale > 0 ? scale : 1.0;

  std::wstring joined;
  for (size_t i = 0; i < snapshot.lines.size(); ++i) {
    if (i > 0) {
      joined.push_back(L'\n');
    }
    joined += WStringFromUtf8(snapshot.lines[i]);
  }

  std::wstringstream keyBuilder;
  keyBuilder << joined << L"|" << WStringFromUtf8(snapshot.fontFamily) << L"|"
             << fontSize << L"|"
             << snapshot.textColorArgb << L"|" << videoLeft << L"|"
             << videoBottomFromTop << L"|" << availableWidth << L"|"
             << bottomInset << L"|" << s << L"|" << snapshot.lineHeight;
  const std::string key = Utf8FromWString(keyBuilder.str());
  if (key == subtitleKey_ && subtitleHandle_.srv) {
    *outTexture = subtitleHandle_;
    *outRect = subtitleRect_;
    return true;
  }

  auto format =
      GetDanmakuFormat(ResolveFamily(snapshot.fontFamily), fontSize * s);
  if (!format || joined.empty()) {
    return false;
  }
  Microsoft::WRL::ComPtr<IDWriteTextLayout> layout;
  if (FAILED(dwriteFactory_->CreateTextLayout(
          joined.c_str(), static_cast<UINT32>(joined.size()), format.Get(),
          static_cast<FLOAT>(availableWidth * s), 100000.0f, &layout)) ||
      !layout) {
    return false;
  }
  layout->SetWordWrapping(DWRITE_WORD_WRAPPING_WHOLE_WORD);
  layout->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_CENTER);
  layout->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_NEAR);
  const FLOAT lineSpacing = static_cast<FLOAT>(fontSize * snapshot.lineHeight * s);
  layout->SetLineSpacing(DWRITE_LINE_SPACING_METHOD_UNIFORM, lineSpacing,
                         lineSpacing * 0.82f);

  DWRITE_TEXT_METRICS metrics = {};
  if (FAILED(layout->GetMetrics(&metrics))) {
    return false;
  }
  const double textHeight = std::max(1.0, std::ceil(metrics.height / s));
  const double widthPt = std::max(1.0, std::ceil(availableWidth + kPaddingDips * 2));
  const double heightPt = std::max(1.0, std::ceil(textHeight + kPaddingDips * 2));

  std::vector<uint8_t> bgra;
  // Subtitle stroke is ~2pt wide at 0.75 black alpha (matches OverlayHost).
  if (!RasterizeTextLayout(layout.Get(), kPaddingDips, kPaddingDips, s, widthPt,
                           heightPt, snapshot.textColorArgb, 1.1, 0.75, &bgra)) {
    return false;
  }
  const uint32_t pixelW =
      std::max(1u, static_cast<uint32_t>(std::ceil(widthPt * s)));
  const uint32_t pixelH =
      std::max(1u, static_cast<uint32_t>(std::ceil(heightPt * s)));
  auto uploaded = UploadTexture(device_.Get(), bgra, pixelW, pixelH, widthPt,
                                heightPt);
  if (!uploaded) {
    return false;
  }

  const double boxBottomFromScreenTop = videoBottomFromTop - bottomInset;
  const double boxTopFromScreenTop = boxBottomFromScreenTop - textHeight;
  subtitleKey_ = key;
  subtitleHandle_.srv = uploaded->srv;
  subtitleHandle_.widthPt = widthPt;
  subtitleHandle_.heightPt = heightPt;
  subtitleRect_ = Rect{videoLeft + horizontalInset - kPaddingDips,
                       boxTopFromScreenTop - kPaddingDips, widthPt, heightPt};
  *outTexture = subtitleHandle_;
  *outRect = subtitleRect_;
  return true;
}

double TextRasterizer::SubtitleTextHeightForTest(const std::string& joined,
                                                 double fontSize) {
  return fontSize * (joined.empty() ? 0.0 : 1.35);
}

}  // namespace composition
}  // namespace media_kit_video
