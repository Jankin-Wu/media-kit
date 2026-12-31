// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#include "quad_renderer.h"

#include <d3dcompiler.h>
#include <algorithm>
#include <cstring>

namespace media_kit_video {
namespace composition {

namespace {

const char kShaderSource[] = R"(
cbuffer QuadParams : register(b0) {
  float uMode;          // 0 = blit passthrough, 1 = SDR overlay, 2 = PQ overlay
  float uLinearScale;   // reference white luminance / 10000 (e.g. 203/10000)
  float2 uPad;
};

struct VSInput {
  float2 pos : POSITION;
  float2 uv : TEXCOORD0;
  float opacity : OPACITY;
};

struct VSOutput {
  float4 pos : SV_POSITION;
  float2 uv : TEXCOORD0;
  float opacity : OPACITY;
};

VSOutput VSMain(VSInput input) {
  VSOutput output;
  output.pos = float4(input.pos, 0.0f, 1.0f);
  output.uv = input.uv;
  output.opacity = input.opacity;
  return output;
}

Texture2D tex0 : register(t0);
SamplerState samp0 : register(s0);

float srgbToLinear1(float v) {
  v = saturate(v);
  return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4);
}

float pqEncode1(float l) {
  float L = max(l, 0.0);
  float m1 = 0.1593017578125;
  float m2 = 78.84375;
  float c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875;
  float y = pow(L, m1);
  return pow((c1 + c2 * y) / (1.0 + c3 * y), m2);
}

float4 PSMain(VSOutput input) : SV_Target {
  float4 c = tex0.Sample(samp0, input.uv);
  float op = saturate(input.opacity);
  float a = saturate(c.a * op);
  if (uMode > 1.5) {
    // Text textures hold premultiplied sRGB. Unpremultiply, convert to linear
    // light at reference white, PQ encode, then premultiply in signal space.
    float3 srgbStraight = a > 1e-4 ? saturate((c.rgb * op) / a) : float3(0, 0, 0);
    float3 lin = float3(srgbToLinear1(srgbStraight.r),
                        srgbToLinear1(srgbStraight.g),
                        srgbToLinear1(srgbStraight.b));
    float3 pq = float3(pqEncode1(lin.r * uLinearScale),
                       pqEncode1(lin.g * uLinearScale),
                       pqEncode1(lin.b * uLinearScale));
    return float4(pq * a, a);
  }
  return float4(c.rgb * op, a);
}
)";

}  // namespace

bool QuadRenderer::Initialize(ID3D11Device* device,
                              ID3D11DeviceContext* context) {
  device_ = device;
  context_ = context;
  return device_ && context_ && CreateResources(device_.Get());
}

bool QuadRenderer::CreateResources(ID3D11Device* device) {
  Microsoft::WRL::ComPtr<ID3DBlob> vsBlob;
  Microsoft::WRL::ComPtr<ID3DBlob> psBlob;
  Microsoft::WRL::ComPtr<ID3DBlob> errorBlob;

  HRESULT hr = D3DCompile(kShaderSource, strlen(kShaderSource), "OverlayQuad",
                          nullptr, nullptr, "VSMain", "vs_4_0",
                          D3DCOMPILE_ENABLE_STRICTNESS, 0, &vsBlob, &errorBlob);
  if (FAILED(hr)) {
    errorBlob.Reset();
    return false;
  }
  hr = D3DCompile(kShaderSource, strlen(kShaderSource), "OverlayQuad", nullptr,
                  nullptr, "PSMain", "ps_4_0", D3DCOMPILE_ENABLE_STRICTNESS, 0,
                  &psBlob, &errorBlob);
  if (FAILED(hr)) {
    errorBlob.Reset();
    return false;
  }

  if (FAILED(device->CreateVertexShader(vsBlob->GetBufferPointer(),
                                        vsBlob->GetBufferSize(), nullptr,
                                        &vertexShader_)) ||
      FAILED(device->CreatePixelShader(psBlob->GetBufferPointer(),
                                       psBlob->GetBufferSize(), nullptr,
                                       &pixelShader_))) {
    return false;
  }

  struct Vertex {
    float x, y, u, v, opacity;
  };
  D3D11_INPUT_ELEMENT_DESC elements[3] = {
      {"POSITION", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 0,
       D3D11_INPUT_PER_VERTEX_DATA, 0},
      {"TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 8, D3D11_INPUT_PER_VERTEX_DATA,
       0},
      {"OPACITY", 0, DXGI_FORMAT_R32_FLOAT, 0, 16, D3D11_INPUT_PER_VERTEX_DATA, 0},
  };
  if (FAILED(device->CreateInputLayout(elements, 3, vsBlob->GetBufferPointer(),
                                       vsBlob->GetBufferSize(), &inputLayout_))) {
    return false;
  }

  D3D11_BUFFER_DESC vbDesc = {};
  vbDesc.Usage = D3D11_USAGE_DYNAMIC;
  vbDesc.ByteWidth = sizeof(Vertex) * 6 * kMaxQuads;
  vbDesc.BindFlags = D3D11_BIND_VERTEX_BUFFER;
  vbDesc.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
  if (FAILED(device->CreateBuffer(&vbDesc, nullptr, &vertexBuffer_))) {
    return false;
  }

  D3D11_BUFFER_DESC cbDesc = {};
  cbDesc.Usage = D3D11_USAGE_DYNAMIC;
  cbDesc.ByteWidth = 16;
  cbDesc.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
  cbDesc.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
  if (FAILED(device->CreateBuffer(&cbDesc, nullptr, &constantBuffer_))) {
    return false;
  }

  D3D11_BLEND_DESC blendDesc = {};
  blendDesc.RenderTarget[0].BlendEnable = TRUE;
  blendDesc.RenderTarget[0].SrcBlend = D3D11_BLEND_ONE;
  blendDesc.RenderTarget[0].DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
  blendDesc.RenderTarget[0].BlendOp = D3D11_BLEND_OP_ADD;
  blendDesc.RenderTarget[0].SrcBlendAlpha = D3D11_BLEND_ONE;
  blendDesc.RenderTarget[0].DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
  blendDesc.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
  blendDesc.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
  if (FAILED(device->CreateBlendState(&blendDesc, &blendState_))) {
    return false;
  }

  D3D11_RASTERIZER_DESC rsDesc = {};
  rsDesc.FillMode = D3D11_FILL_SOLID;
  rsDesc.CullMode = D3D11_CULL_NONE;
  rsDesc.DepthClipEnable = TRUE;
  rsDesc.ScissorEnable = FALSE;
  if (FAILED(device->CreateRasterizerState(&rsDesc, &rasterizerState_))) {
    return false;
  }

  D3D11_DEPTH_STENCIL_DESC dsDesc = {};
  dsDesc.DepthEnable = FALSE;
  dsDesc.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ZERO;
  dsDesc.DepthFunc = D3D11_COMPARISON_ALWAYS;
  dsDesc.StencilEnable = FALSE;
  if (FAILED(device->CreateDepthStencilState(&dsDesc, &depthStencilState_))) {
    return false;
  }

  D3D11_SAMPLER_DESC sampDesc = {};
  sampDesc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
  sampDesc.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
  sampDesc.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
  sampDesc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
  sampDesc.MaxLOD = D3D11_FLOAT32_MAX;
  sampDesc.ComparisonFunc = D3D11_COMPARISON_ALWAYS;
  if (FAILED(device->CreateSamplerState(&sampDesc, &samplerLinear_))) {
    return false;
  }
  sampDesc.Filter = D3D11_FILTER_MIN_MAG_MIP_POINT;
  if (FAILED(device->CreateSamplerState(&sampDesc, &samplerPoint_))) {
    return false;
  }
  return true;
}

void QuadRenderer::RenderQuads(ID3D11RenderTargetView* targetView,
                               int targetWidthPx,
                               int targetHeightPx,
                               double areaDipsW,
                               double areaDipsH,
                               const std::vector<QuadSpec>& quads,
                               bool clearTarget,
                               QuadPassMode passMode) {
  if (!targetView || targetWidthPx <= 0 || targetHeightPx <= 0 ||
      areaDipsW <= 0 || areaDipsH <= 0 || !context_) {
    return;
  }

  context_->OMSetRenderTargets(1, &targetView, nullptr);
  if (clearTarget) {
    const float clearColor[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    context_->ClearRenderTargetView(targetView, clearColor);
  }

  struct Vertex {
    float x, y, u, v, opacity;
  };
  std::vector<Vertex> vertices;
  vertices.reserve(std::min<size_t>(quads.size(), kMaxQuads) * 6u);
  std::vector<ID3D11ShaderResourceView*> quadSrvs;
  quadSrvs.reserve(std::min<size_t>(quads.size(), kMaxQuads));

  for (const auto& q : quads) {
    if (quadSrvs.size() >= kMaxQuads) {
      break;
    }
    if (!q.srv || q.rect.width <= 0 || q.rect.height <= 0 || q.opacity <= 0.0f) {
      continue;
    }
    const float x0 = static_cast<float>((q.rect.x / areaDipsW) * 2.0 - 1.0);
    const float x1 = static_cast<float>(
        ((q.rect.x + q.rect.width) / areaDipsW) * 2.0 - 1.0);
    const float y0 = static_cast<float>(1.0 - (q.rect.y / areaDipsH) * 2.0);
    const float y1 = static_cast<float>(
        1.0 - ((q.rect.y + q.rect.height) / areaDipsH) * 2.0);
    const float op = std::max(0.0f, std::min(1.0f, q.opacity));
    vertices.push_back({x0, y0, 0.0f, 0.0f, op});
    vertices.push_back({x1, y0, 1.0f, 0.0f, op});
    vertices.push_back({x0, y1, 0.0f, 1.0f, op});
    vertices.push_back({x1, y0, 1.0f, 0.0f, op});
    vertices.push_back({x1, y1, 1.0f, 1.0f, op});
    vertices.push_back({x0, y1, 0.0f, 1.0f, op});
    quadSrvs.push_back(q.srv);
  }

  if (!vertices.empty()) {
    D3D11_MAPPED_SUBRESOURCE mapped = {};
    if (SUCCEEDED(context_->Map(vertexBuffer_.Get(), 0, D3D11_MAP_WRITE_DISCARD,
                                0, &mapped))) {
      std::memcpy(mapped.pData, vertices.data(),
                  vertices.size() * sizeof(Vertex));
      context_->Unmap(vertexBuffer_.Get(), 0);

      struct Params {
        float mode;
        float linearScale;
        float pad0, pad1;
      } params{};
      params.mode = static_cast<float>(passMode);
      params.linearScale = 203.0f / 10000.0f;
      D3D11_MAPPED_SUBRESOURCE cbMapped = {};
      if (SUCCEEDED(context_->Map(constantBuffer_.Get(), 0,
                                  D3D11_MAP_WRITE_DISCARD, 0, &cbMapped))) {
        std::memcpy(cbMapped.pData, &params, sizeof(params));
        context_->Unmap(constantBuffer_.Get(), 0);
      }

      D3D11_VIEWPORT viewport = {};
      viewport.Width = static_cast<float>(targetWidthPx);
      viewport.Height = static_cast<float>(targetHeightPx);
      viewport.MaxDepth = 1.0f;
      context_->RSSetViewports(1, &viewport);
      context_->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
      context_->IASetInputLayout(inputLayout_.Get());
      UINT stride = sizeof(Vertex);
      UINT offset = 0;
      context_->IASetVertexBuffers(0, 1, vertexBuffer_.GetAddressOf(), &stride,
                                   &offset);
      context_->VSSetShader(vertexShader_.Get(), nullptr, 0);
      context_->PSSetShader(pixelShader_.Get(), nullptr, 0);
      context_->PSSetConstantBuffers(0, 1, constantBuffer_.GetAddressOf());
      context_->PSSetSamplers(0, 1, samplerLinear_.GetAddressOf());
      const float blendFactor[4] = {0.0f, 0.0f, 0.0f, 0.0f};
      context_->OMSetBlendState(blendState_.Get(), blendFactor, 0xFFFFFFFF);
      context_->RSSetState(rasterizerState_.Get());
      context_->OMSetDepthStencilState(depthStencilState_.Get(), 0);

      for (size_t i = 0; i < quadSrvs.size(); ++i) {
        context_->PSSetShaderResources(0, 1, &quadSrvs[i]);
        context_->Draw(6, static_cast<UINT>(i) * 6u);
      }
      ID3D11ShaderResourceView* nullSrv = nullptr;
      context_->PSSetShaderResources(0, 1, &nullSrv);
    }
  }
  context_->OMSetRenderTargets(0, nullptr, nullptr);
}

void QuadRenderer::Blit(ID3D11RenderTargetView* targetView,
                        int targetWidthPx,
                        int targetHeightPx,
                        ID3D11ShaderResourceView* sourceSrv) {
  if (!targetView || !sourceSrv || targetWidthPx <= 0 || targetHeightPx <= 0 ||
      !context_) {
    return;
  }
  QuadSpec spec;
  spec.srv = sourceSrv;
  spec.rect = Rect{0.0, 0.0, static_cast<double>(targetWidthPx),
                   static_cast<double>(targetHeightPx)};
  spec.opacity = 1.0f;
  RenderQuads(targetView, targetWidthPx, targetHeightPx,
              static_cast<double>(targetWidthPx),
              static_cast<double>(targetHeightPx), {spec}, true,
              kQuadPassBlit);
}

}  // namespace composition
}  // namespace media_kit_video
