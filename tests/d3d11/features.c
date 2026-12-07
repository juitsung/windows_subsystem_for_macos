/*
 * SPDX-License-Identifier: GPL-2.0-or-later
 *
 * features.c — WSM Game Runtime 的 Direct3D 11 功能測試套件
 *
 * 每個子測試都在離屏 render target / buffer 上執行，讀回結果比對預期值。
 * 不開視窗、不需要 swap chain（swap chain / Present 由 triangle.c 涵蓋）。
 *
 * 輸出（stdout，一行一筆，供 tests/d3d11/run-features.sh 解析）：
 *   adapter=<GPU>  feature_level=<0xb000>
 *   test=<名稱> result=PASS|FAIL|SKIP ms=<耗時> detail=<說明>
 *   summary pass=<n> fail=<n> skip=<n>
 *
 * 結果語意：
 *   PASS  讀回結果符合預期
 *   FAIL  API 失敗或結果不符（runtime / 轉譯層問題）
 *   SKIP  前置條件不成立：例如 HLSL 在執行期編譯失敗（Wine d3dcompiler/vkd3d 的限制，
 *         與轉譯層無關；遊戲出貨的是預先編譯好的 bytecode）、或硬體回報不支援
 *
 * 結束碼：FAIL 的數量（0 = 全部 PASS/SKIP）；裝置建立失敗回傳 100。
 *
 * 只使用 C 與 COM C 介面（COBJMACROS）；以 winegcc 交叉編譯（見 run-features.sh）。
 */
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <initguid.h>   /* 唯一編譯單元：在此定義 IID */
#include <d3d11.h>
#include <dxgi.h>
#include <d3dcompiler.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>

/* ========================================================================== */
/* 共用基礎設施                                                               */
/* ========================================================================== */

typedef enum { R_PASS, R_FAIL, R_SKIP } Result;

static ID3D11Device        *g_dev;
static ID3D11DeviceContext *g_ctx;
static ID3D11RasterizerState *g_rs;    /* CULL_NONE + MultisampleEnable，所有測試共用 */
static char g_detail[512];

#define SAFE_RELEASE(p) do { if (p) { IUnknown_Release((IUnknown *)(p)); (p) = NULL; } } while (0)

static void set_detail(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(g_detail, sizeof(g_detail), fmt, ap);
    va_end(ap);
}

/* HLSL 編譯失敗的專用 HRESULT，讓呼叫端回報 SKIP(compile) 而不是 FAIL */
#define WSM_E_COMPILE ((HRESULT)0xA0000001)

/* 執行期編譯 HLSL；失敗時把編譯器錯誤的第一行放進 detail */
static HRESULT compile(const char *src, const char *entry, const char *target, ID3DBlob **out)
{
    ID3DBlob *err = NULL;
    HRESULT hr = D3DCompile(src, strlen(src), "features.hlsl", NULL, NULL, entry, target,
                            D3DCOMPILE_OPTIMIZATION_LEVEL1, 0, out, &err);
    if (FAILED(hr)) {
        char line[200] = "";
        if (err) {
            const char *msg = (const char *)ID3D10Blob_GetBufferPointer(err);
            size_t n = strcspn(msg, "\r\n");
            if (n >= sizeof(line)) n = sizeof(line) - 1;
            memcpy(line, msg, n); line[n] = 0;
        }
        set_detail("compile %s(%s) hr=0x%08lx %s", entry, target, (unsigned long)hr, line);
        SAFE_RELEASE(err);
        return WSM_E_COMPILE;
    }
    SAFE_RELEASE(err);
    return S_OK;
}

/* 各種 shader 的「編譯 + 建立」輔助函式；建立失敗時記錄 detail */
#define DEFINE_MAKE_SHADER(fn, Type, create, profile)                                        \
static HRESULT fn(const char *src, const char *entry, Type **out)                            \
{                                                                                            \
    ID3DBlob *b = NULL;                                                                      \
    HRESULT hr = compile(src, entry, profile, &b);                                           \
    if (FAILED(hr)) return hr;                                                               \
    hr = create(g_dev, ID3D10Blob_GetBufferPointer(b), ID3D10Blob_GetBufferSize(b), NULL, out); \
    if (FAILED(hr)) set_detail("%s(%s) hr=0x%08lx", #create, entry, (unsigned long)hr);       \
    SAFE_RELEASE(b);                                                                         \
    return hr;                                                                               \
}
DEFINE_MAKE_SHADER(make_vs, ID3D11VertexShader,   ID3D11Device_CreateVertexShader,   "vs_5_0")
DEFINE_MAKE_SHADER(make_ps, ID3D11PixelShader,    ID3D11Device_CreatePixelShader,    "ps_5_0")
DEFINE_MAKE_SHADER(make_gs, ID3D11GeometryShader, ID3D11Device_CreateGeometryShader, "gs_5_0")
DEFINE_MAKE_SHADER(make_hs, ID3D11HullShader,     ID3D11Device_CreateHullShader,     "hs_5_0")
DEFINE_MAKE_SHADER(make_ds, ID3D11DomainShader,   ID3D11Device_CreateDomainShader,   "ds_5_0")
DEFINE_MAKE_SHADER(make_cs, ID3D11ComputeShader,  ID3D11Device_CreateComputeShader,  "cs_5_0")

/* 失敗處理：編譯錯誤 → SKIP，其餘 → FAIL */
#define CHECK_SHADER(expr) do { HRESULT _h = (expr); if (_h == WSM_E_COMPILE) { res = R_SKIP; goto done; } \
                                if (FAILED(_h)) { res = R_FAIL; goto done; } } while (0)
#define CHECK_HR(expr, what) do { HRESULT _h = (expr); if (FAILED(_h)) { \
                                set_detail("%s hr=0x%08lx", what, (unsigned long)_h); res = R_FAIL; goto done; } } while (0)

/* 離屏 render target（可選 SRV / MSAA） */
typedef struct {
    ID3D11Texture2D          *tex;
    ID3D11RenderTargetView   *rtv;
    ID3D11ShaderResourceView *srv;
    UINT w, h;
} Target;

static HRESULT target_create(Target *t, UINT w, UINT h, UINT samples, BOOL with_srv)
{
    D3D11_TEXTURE2D_DESC td;
    HRESULT hr;

    memset(t, 0, sizeof(*t));
    memset(&td, 0, sizeof(td));
    t->w = w; t->h = h;
    td.Width = w; td.Height = h; td.MipLevels = 1; td.ArraySize = 1;
    td.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    td.SampleDesc.Count = samples;
    td.Usage = D3D11_USAGE_DEFAULT;
    td.BindFlags = D3D11_BIND_RENDER_TARGET | (with_srv ? D3D11_BIND_SHADER_RESOURCE : 0);
    if (FAILED(hr = ID3D11Device_CreateTexture2D(g_dev, &td, NULL, &t->tex))) return hr;
    if (FAILED(hr = ID3D11Device_CreateRenderTargetView(g_dev, (ID3D11Resource *)t->tex, NULL, &t->rtv))) return hr;
    if (with_srv)
        hr = ID3D11Device_CreateShaderResourceView(g_dev, (ID3D11Resource *)t->tex, NULL, &t->srv);
    return hr;
}

static void target_release(Target *t)
{
    SAFE_RELEASE(t->srv);
    SAFE_RELEASE(t->rtv);
    SAFE_RELEASE(t->tex);
}

/* 綁定 render target（可選 depth）與 viewport、共用 rasterizer state */
static void bind_target(ID3D11DeviceContext *ctx, Target *t, ID3D11DepthStencilView *dsv)
{
    D3D11_VIEWPORT vp = { 0.0f, 0.0f, (float)t->w, (float)t->h, 0.0f, 1.0f };
    ID3D11DeviceContext_OMSetRenderTargets(ctx, 1, &t->rtv, dsv);
    ID3D11DeviceContext_RSSetViewports(ctx, 1, &vp);
    ID3D11DeviceContext_RSSetState(ctx, g_rs);
}

/* 讀回非 MSAA 的 RGBA8 紋理到 out（w*h*4 bytes） */
static HRESULT read_pixels(ID3D11Texture2D *tex, UINT w, UINT h, BYTE *out)
{
    D3D11_TEXTURE2D_DESC td;
    ID3D11Texture2D *staging = NULL;
    D3D11_MAPPED_SUBRESOURCE map;
    HRESULT hr;
    UINT y;

    memset(&td, 0, sizeof(td));
    td.Width = w; td.Height = h; td.MipLevels = 1; td.ArraySize = 1;
    td.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    td.SampleDesc.Count = 1;
    td.Usage = D3D11_USAGE_STAGING;
    td.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (FAILED(hr = ID3D11Device_CreateTexture2D(g_dev, &td, NULL, &staging))) return hr;
    ID3D11DeviceContext_CopyResource(g_ctx, (ID3D11Resource *)staging, (ID3D11Resource *)tex);
    if (SUCCEEDED(hr = ID3D11DeviceContext_Map(g_ctx, (ID3D11Resource *)staging, 0, D3D11_MAP_READ, 0, &map))) {
        for (y = 0; y < h; y++)
            memcpy(out + y * w * 4, (const BYTE *)map.pData + y * map.RowPitch, w * 4);
        ID3D11DeviceContext_Unmap(g_ctx, (ID3D11Resource *)staging, 0);
    }
    SAFE_RELEASE(staging);
    return hr;
}

/* 比對單一像素；不符時記錄實際值 */
static int px_is(const BYTE *img, UINT w, UINT x, UINT y, int r, int g, int b, int a, int tol, const char *what)
{
    const BYTE *p = img + (y * w + x) * 4;
    if (abs(p[0] - r) <= tol && abs(p[1] - g) <= tol && abs(p[2] - b) <= tol && abs(p[3] - a) <= tol)
        return 1;
    set_detail("%s at (%u,%u): got %u,%u,%u,%u expected %d,%d,%d,%d", what, x, y, p[0], p[1], p[2], p[3], r, g, b, a);
    return 0;
}

/* 建立常數緩衝區（DEFAULT / DYNAMIC，可給初始資料） */
static HRESULT make_cb(UINT size, D3D11_USAGE usage, const void *init, ID3D11Buffer **out)
{
    D3D11_BUFFER_DESC bd;
    D3D11_SUBRESOURCE_DATA sd;
    memset(&bd, 0, sizeof(bd));
    bd.ByteWidth = (size + 15) & ~15u;
    bd.Usage = usage;
    bd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    bd.CPUAccessFlags = usage == D3D11_USAGE_DYNAMIC ? D3D11_CPU_ACCESS_WRITE : 0;
    sd.pSysMem = init; sd.SysMemPitch = 0; sd.SysMemSlicePitch = 0;
    return ID3D11Device_CreateBuffer(g_dev, &bd, init ? &sd : NULL, out);
}

/* ========================================================================== */
/* HLSL 原始碼                                                                */
/* ========================================================================== */

/* 全螢幕三角形（由 SV_VertexID 產生，不需要 vertex buffer），uv (0,0) = 左上 */
#define HLSL_FULLSCREEN                                                                    \
    "struct V { float4 pos : SV_Position; float2 uv : TEXCOORD0; };\n"                     \
    "V vs_full(uint id : SV_VertexID) {\n"                                                 \
    "    V o; float2 uv = float2((id << 1) & 2, id & 2);\n"                                \
    "    o.uv = uv; o.pos = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1); return o;\n" \
    "}\n"

static const char SRC_TEX[] = HLSL_FULLSCREEN
    "Texture2D t0 : register(t0); SamplerState s0 : register(s0);\n"
    "float4 ps_tex(V i) : SV_Target { return t0.Sample(s0, i.uv); }\n";

/* 以常數緩衝區指定顏色與深度的全螢幕三角形 */
static const char SRC_CB[] =
    "cbuffer C : register(b0) { float4 color; float depth; float3 pad; };\n"
    "float4 vs_cb(uint id : SV_VertexID) : SV_Position {\n"
    "    float2 uv = float2((id << 1) & 2, id & 2);\n"
    "    return float4(uv * float2(2, -2) + float2(-1, 1), depth, 1);\n"
    "}\n"
    "float4 ps_cb(float4 pos : SV_Position) : SV_Target { return color; }\n";

typedef struct { float color[4]; float depth; float pad[3]; } CBData;

/* MSAA：斜邊不對齊像素的三角形 */
static const char SRC_MSAA[] =
    "float4 vs_msaa(uint id : SV_VertexID) : SV_Position {\n"
    "    float2 p = id == 0 ? float2(-1, -1) : (id == 1 ? float2(-1, 1) : float2(1, -0.9));\n"
    "    return float4(p, 0, 1);\n"
    "}\n"
    "float4 ps_white(float4 pos : SV_Position) : SV_Target { return float4(1, 1, 1, 1); }\n";

/* Instancing：每個 instance 畫一個半邊矩形（6 個頂點），instance 0 紅、1 綠 */
static const char SRC_INST[] =
    "struct V3 { float4 pos : SV_Position; float4 col : COLOR; };\n"
    "V3 vs_inst(uint id : SV_VertexID, uint inst : SV_InstanceID) {\n"
    "    float u = (id == 1 || id == 3 || id == 4) ? 1.0 : 0.0;\n"
    "    float v = (id == 2 || id == 4 || id == 5) ? 1.0 : 0.0;\n"
    "    V3 o; o.pos = float4(-1.0 + (float)inst + u, -1.0 + 2.0 * v, 0, 1);\n"
    "    o.col = inst == 0 ? float4(1, 0, 0, 1) : float4(0, 1, 0, 1); return o;\n"
    "}\n"
    "float4 ps_inst(V3 i) : SV_Target { return i.col; }\n";

static const char SRC_CS[] =
    "RWBuffer<uint> buf : register(u0);\n"
    "[numthreads(64, 1, 1)] void cs_main(uint3 id : SV_DispatchThreadID) { buf[id.x] = id.x * id.x + 1; }\n";

/* Geometry shader：把一個點展開成覆蓋全螢幕的三角形 */
static const char SRC_GS[] =
    "struct G { float4 pos : SV_Position; };\n"
    "G vs_point(uint id : SV_VertexID) { G o; o.pos = float4(0, 0, 0, 1); return o; }\n"
    "[maxvertexcount(3)] void gs_main(point G p[1], inout TriangleStream<G> s) {\n"
    "    G o; o.pos = float4(-1, -1, 0, 1); s.Append(o);\n"
    "    o.pos = float4(-1, 3, 0, 1); s.Append(o);\n"
    "    o.pos = float4(3, -1, 0, 1); s.Append(o);\n"
    "}\n"
    "float4 ps_magenta(G i) : SV_Target { return float4(1, 0, 1, 1); }\n";

/* Tessellation：三角形 patch，細分係數 4，DS 以重心座標內插位置 */
static const char SRC_TESS[] =
    "struct VSO { float3 pos : POS; };\n"
    "VSO vs_tess(uint id : SV_VertexID) {\n"
    "    VSO o; o.pos = id == 0 ? float3(-1, -1, 0) : (id == 1 ? float3(-1, 3, 0) : float3(3, -1, 0)); return o;\n"
    "}\n"
    "struct PC { float e[3] : SV_TessFactor; float i : SV_InsideTessFactor; };\n"
    "PC hs_const(InputPatch<VSO, 3> p) { PC c; c.e[0] = 4; c.e[1] = 4; c.e[2] = 4; c.i = 4; return c; }\n"
    "[domain(\"tri\")] [partitioning(\"integer\")] [outputtopology(\"triangle_cw\")]\n"
    "[outputcontrolpoints(3)] [patchconstantfunc(\"hs_const\")]\n"
    "VSO hs_main(InputPatch<VSO, 3> p, uint i : SV_OutputControlPointID) { return p[i]; }\n"
    "struct DSO { float4 pos : SV_Position; };\n"
    "[domain(\"tri\")] DSO ds_main(PC c, float3 b : SV_DomainLocation, const OutputPatch<VSO, 3> p) {\n"
    "    DSO o; o.pos = float4(p[0].pos * b.x + p[1].pos * b.y + p[2].pos * b.z, 1); return o;\n"
    "}\n"
    "float4 ps_cyan(DSO i) : SV_Target { return float4(0, 1, 1, 1); }\n";

/* Stream output：VS 輸出可預期的位置，透過 SO 寫入 buffer */
static const char SRC_SO[] =
    "float4 vs_so(uint id : SV_VertexID) : SV_Position { return float4(id * 0.25, id * 0.5, 0.5, 1); }\n";

/* ========================================================================== */
/* 子測試                                                                     */
/* ========================================================================== */

static Result test_clear(void)
{
    Result res = R_FAIL;
    Target t;
    BYTE img[16 * 16 * 4];
    static const float c[4] = { 0.25f, 0.5f, 0.75f, 1.0f };

    CHECK_HR(target_create(&t, 16, 16, 1, FALSE), "target_create");
    ID3D11DeviceContext_ClearRenderTargetView(g_ctx, t.rtv, c);
    CHECK_HR(read_pixels(t.tex, 16, 16, img), "read_pixels");
    res = px_is(img, 16, 8, 8, 64, 128, 191, 255, 2, "clear") ? R_PASS : R_FAIL;
done:
    target_release(&t);
    return res;
}

/* 2x2 貼圖（左上紅、右上綠、左下藍、右下白），point 取樣，檢查四個象限 */
static Result test_texture(void)
{
    Result res = R_FAIL;
    Target t;
    ID3D11Texture2D *tex = NULL;
    ID3D11ShaderResourceView *srv = NULL;
    ID3D11SamplerState *smp = NULL;
    ID3D11VertexShader *vs = NULL;
    ID3D11PixelShader *ps = NULL;
    D3D11_TEXTURE2D_DESC td;
    D3D11_SUBRESOURCE_DATA sd;
    D3D11_SAMPLER_DESC sdsc;
    static const UINT texels[4] = { 0xff0000ff, 0xff00ff00, 0xffff0000, 0xffffffff };  /* ABGR */
    BYTE img[64 * 64 * 4];

    memset(&t, 0, sizeof(t));
    CHECK_SHADER(make_vs(SRC_TEX, "vs_full", &vs));
    CHECK_SHADER(make_ps(SRC_TEX, "ps_tex", &ps));
    CHECK_HR(target_create(&t, 64, 64, 1, FALSE), "target_create");

    memset(&td, 0, sizeof(td));
    td.Width = 2; td.Height = 2; td.MipLevels = 1; td.ArraySize = 1;
    td.Format = DXGI_FORMAT_R8G8B8A8_UNORM; td.SampleDesc.Count = 1;
    td.Usage = D3D11_USAGE_IMMUTABLE; td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    sd.pSysMem = texels; sd.SysMemPitch = 8; sd.SysMemSlicePitch = 0;
    CHECK_HR(ID3D11Device_CreateTexture2D(g_dev, &td, &sd, &tex), "CreateTexture2D");
    CHECK_HR(ID3D11Device_CreateShaderResourceView(g_dev, (ID3D11Resource *)tex, NULL, &srv), "CreateSRV");

    memset(&sdsc, 0, sizeof(sdsc));
    sdsc.Filter = D3D11_FILTER_MIN_MAG_MIP_POINT;
    sdsc.AddressU = sdsc.AddressV = sdsc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    sdsc.MaxLOD = D3D11_FLOAT32_MAX;
    CHECK_HR(ID3D11Device_CreateSamplerState(g_dev, &sdsc, &smp), "CreateSamplerState");

    bind_target(g_ctx, &t, NULL);
    ID3D11DeviceContext_IASetPrimitiveTopology(g_ctx, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D11DeviceContext_VSSetShader(g_ctx, vs, NULL, 0);
    ID3D11DeviceContext_PSSetShader(g_ctx, ps, NULL, 0);
    ID3D11DeviceContext_PSSetShaderResources(g_ctx, 0, 1, &srv);
    ID3D11DeviceContext_PSSetSamplers(g_ctx, 0, 1, &smp);
    ID3D11DeviceContext_Draw(g_ctx, 3, 0);

    CHECK_HR(read_pixels(t.tex, 64, 64, img), "read_pixels");
    res = (px_is(img, 64, 16, 16, 255, 0, 0, 255, 2, "top-left") &&
           px_is(img, 64, 48, 16, 0, 255, 0, 255, 2, "top-right") &&
           px_is(img, 64, 16, 48, 0, 0, 255, 255, 2, "bottom-left") &&
           px_is(img, 64, 48, 48, 255, 255, 255, 255, 2, "bottom-right")) ? R_PASS : R_FAIL;
done:
    SAFE_RELEASE(smp); SAFE_RELEASE(srv); SAFE_RELEASE(tex);
    SAFE_RELEASE(ps); SAFE_RELEASE(vs);
    target_release(&t);
    return res;
}

/* 共用：以 SRC_CB 畫一次全螢幕（指定顏色、深度） */
static void draw_cb(ID3D11DeviceContext *ctx, ID3D11VertexShader *vs, ID3D11PixelShader *ps, ID3D11Buffer *cb)
{
    ID3D11DeviceContext_IASetPrimitiveTopology(ctx, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D11DeviceContext_VSSetShader(ctx, vs, NULL, 0);
    ID3D11DeviceContext_PSSetShader(ctx, ps, NULL, 0);
    ID3D11DeviceContext_VSSetConstantBuffers(ctx, 0, 1, &cb);
    ID3D11DeviceContext_PSSetConstantBuffers(ctx, 0, 1, &cb);
    ID3D11DeviceContext_Draw(ctx, 3, 0);
}

/* 深度測試：先畫近（z=0.2 紅），再畫遠（z=0.8 綠），LESS 比較 → 應維持紅色 */
static Result test_depth(void)
{
    Result res = R_FAIL;
    Target t;
    ID3D11Texture2D *ds_tex = NULL;
    ID3D11DepthStencilView *dsv = NULL;
    ID3D11DepthStencilState *dss = NULL;
    ID3D11VertexShader *vs = NULL;
    ID3D11PixelShader *ps = NULL;
    ID3D11Buffer *cb = NULL;
    D3D11_TEXTURE2D_DESC td;
    D3D11_DEPTH_STENCIL_DESC dd;
    CBData d;
    BYTE img[32 * 32 * 4];

    memset(&t, 0, sizeof(t));
    CHECK_SHADER(make_vs(SRC_CB, "vs_cb", &vs));
    CHECK_SHADER(make_ps(SRC_CB, "ps_cb", &ps));
    CHECK_HR(target_create(&t, 32, 32, 1, FALSE), "target_create");

    memset(&td, 0, sizeof(td));
    td.Width = 32; td.Height = 32; td.MipLevels = 1; td.ArraySize = 1;
    td.Format = DXGI_FORMAT_D24_UNORM_S8_UINT; td.SampleDesc.Count = 1;
    td.Usage = D3D11_USAGE_DEFAULT; td.BindFlags = D3D11_BIND_DEPTH_STENCIL;
    CHECK_HR(ID3D11Device_CreateTexture2D(g_dev, &td, NULL, &ds_tex), "CreateTexture2D(D24S8)");
    CHECK_HR(ID3D11Device_CreateDepthStencilView(g_dev, (ID3D11Resource *)ds_tex, NULL, &dsv), "CreateDSV");

    memset(&dd, 0, sizeof(dd));
    dd.DepthEnable = TRUE; dd.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ALL; dd.DepthFunc = D3D11_COMPARISON_LESS;
    CHECK_HR(ID3D11Device_CreateDepthStencilState(g_dev, &dd, &dss), "CreateDepthStencilState");
    CHECK_HR(make_cb(sizeof(CBData), D3D11_USAGE_DEFAULT, NULL, &cb), "CreateBuffer(cb)");

    bind_target(g_ctx, &t, dsv);
    ID3D11DeviceContext_ClearDepthStencilView(g_ctx, dsv, D3D11_CLEAR_DEPTH, 1.0f, 0);
    ID3D11DeviceContext_OMSetDepthStencilState(g_ctx, dss, 0);

    memset(&d, 0, sizeof(d));
    d.color[0] = 1; d.color[3] = 1; d.depth = 0.2f;               /* 近：紅 */
    ID3D11DeviceContext_UpdateSubresource(g_ctx, (ID3D11Resource *)cb, 0, NULL, &d, 0, 0);
    draw_cb(g_ctx, vs, ps, cb);
    memset(&d, 0, sizeof(d));
    d.color[1] = 1; d.color[3] = 1; d.depth = 0.8f;               /* 遠：綠（應被擋掉） */
    ID3D11DeviceContext_UpdateSubresource(g_ctx, (ID3D11Resource *)cb, 0, NULL, &d, 0, 0);
    draw_cb(g_ctx, vs, ps, cb);

    CHECK_HR(read_pixels(t.tex, 32, 32, img), "read_pixels");
    res = px_is(img, 32, 16, 16, 255, 0, 0, 255, 2, "depth (near red must win)") ? R_PASS : R_FAIL;
done:
    SAFE_RELEASE(cb); SAFE_RELEASE(dss); SAFE_RELEASE(dsv); SAFE_RELEASE(ds_tex);
    SAFE_RELEASE(ps); SAFE_RELEASE(vs);
    target_release(&t);
    return res;
}

/* Alpha 混色：藍底 + 紅色 alpha 0.5 → 約 (128,0,128) */
static Result test_blend(void)
{
    Result res = R_FAIL;
    Target t;
    ID3D11BlendState *bs = NULL;
    ID3D11VertexShader *vs = NULL;
    ID3D11PixelShader *ps = NULL;
    ID3D11Buffer *cb = NULL;
    D3D11_BLEND_DESC bd;
    CBData d;
    BYTE img[16 * 16 * 4];
    static const float blue[4] = { 0, 0, 1, 1 };

    memset(&t, 0, sizeof(t));
    CHECK_SHADER(make_vs(SRC_CB, "vs_cb", &vs));
    CHECK_SHADER(make_ps(SRC_CB, "ps_cb", &ps));
    CHECK_HR(target_create(&t, 16, 16, 1, FALSE), "target_create");

    memset(&bd, 0, sizeof(bd));
    bd.RenderTarget[0].BlendEnable = TRUE;
    bd.RenderTarget[0].SrcBlend = D3D11_BLEND_SRC_ALPHA;
    bd.RenderTarget[0].DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
    bd.RenderTarget[0].BlendOp = D3D11_BLEND_OP_ADD;
    bd.RenderTarget[0].SrcBlendAlpha = D3D11_BLEND_ONE;
    bd.RenderTarget[0].DestBlendAlpha = D3D11_BLEND_ZERO;
    bd.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
    bd.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_RED | D3D11_COLOR_WRITE_ENABLE_GREEN |
                                               D3D11_COLOR_WRITE_ENABLE_BLUE;   /* 只寫 RGB：保留底色 alpha=1（Wine 標頭沒有 _RGB 巨集）*/
    CHECK_HR(ID3D11Device_CreateBlendState(g_dev, &bd, &bs), "CreateBlendState");

    memset(&d, 0, sizeof(d));
    d.color[0] = 1; d.color[3] = 0.5f;
    CHECK_HR(make_cb(sizeof(d), D3D11_USAGE_DEFAULT, &d, &cb), "CreateBuffer(cb)");

    bind_target(g_ctx, &t, NULL);
    ID3D11DeviceContext_ClearRenderTargetView(g_ctx, t.rtv, blue);
    ID3D11DeviceContext_OMSetBlendState(g_ctx, bs, NULL, 0xffffffff);
    draw_cb(g_ctx, vs, ps, cb);

    CHECK_HR(read_pixels(t.tex, 16, 16, img), "read_pixels");
    res = px_is(img, 16, 8, 8, 128, 0, 128, 255, 3, "blend") ? R_PASS : R_FAIL;
done:
    SAFE_RELEASE(cb); SAFE_RELEASE(bs); SAFE_RELEASE(ps); SAFE_RELEASE(vs);
    target_release(&t);
    return res;
}

/* 4x MSAA：白色三角形斜邊經 resolve 後必須出現介於黑白之間的像素 */
static Result test_msaa(void)
{
    Result res = R_FAIL;
    Target ms, resolved;
    ID3D11VertexShader *vs = NULL;
    ID3D11PixelShader *ps = NULL;
    UINT quality = 0, i, partial = 0;
    BYTE img[32 * 32 * 4];
    static const float black[4] = { 0, 0, 0, 1 };

    memset(&ms, 0, sizeof(ms)); memset(&resolved, 0, sizeof(resolved));
    if (FAILED(ID3D11Device_CheckMultisampleQualityLevels(g_dev, DXGI_FORMAT_R8G8B8A8_UNORM, 4, &quality)) || !quality) {
        set_detail("4x MSAA not supported for R8G8B8A8_UNORM");
        return R_SKIP;
    }
    CHECK_SHADER(make_vs(SRC_MSAA, "vs_msaa", &vs));
    CHECK_SHADER(make_ps(SRC_MSAA, "ps_white", &ps));
    CHECK_HR(target_create(&ms, 32, 32, 4, FALSE), "target_create(4x)");
    CHECK_HR(target_create(&resolved, 32, 32, 1, FALSE), "target_create(resolve)");

    bind_target(g_ctx, &ms, NULL);
    ID3D11DeviceContext_ClearRenderTargetView(g_ctx, ms.rtv, black);
    ID3D11DeviceContext_IASetPrimitiveTopology(g_ctx, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D11DeviceContext_VSSetShader(g_ctx, vs, NULL, 0);
    ID3D11DeviceContext_PSSetShader(g_ctx, ps, NULL, 0);
    ID3D11DeviceContext_Draw(g_ctx, 3, 0);
    ID3D11DeviceContext_ResolveSubresource(g_ctx, (ID3D11Resource *)resolved.tex, 0, (ID3D11Resource *)ms.tex, 0,
                                           DXGI_FORMAT_R8G8B8A8_UNORM);

    CHECK_HR(read_pixels(resolved.tex, 32, 32, img), "read_pixels");
    for (i = 0; i < 32 * 32; i++)
        if (img[i * 4] > 20 && img[i * 4] < 235) partial++;
    if (partial > 0 && px_is(img, 32, 2, 16, 255, 255, 255, 255, 2, "inside") &&
        px_is(img, 32, 30, 2, 0, 0, 0, 255, 2, "outside")) {
        set_detail("edge pixels with partial coverage: %u", partial);
        res = R_PASS;
    } else if (!partial) {
        set_detail("no partially covered pixels after resolve (MSAA not effective)");
    }
done:
    SAFE_RELEASE(ps); SAFE_RELEASE(vs);
    target_release(&resolved); target_release(&ms);
    return res;
}

static Result test_instancing(void)
{
    Result res = R_FAIL;
    Target t;
    ID3D11VertexShader *vs = NULL;
    ID3D11PixelShader *ps = NULL;
    BYTE img[32 * 32 * 4];
    static const float black[4] = { 0, 0, 0, 1 };

    memset(&t, 0, sizeof(t));
    CHECK_SHADER(make_vs(SRC_INST, "vs_inst", &vs));
    CHECK_SHADER(make_ps(SRC_INST, "ps_inst", &ps));
    CHECK_HR(target_create(&t, 32, 32, 1, FALSE), "target_create");

    bind_target(g_ctx, &t, NULL);
    ID3D11DeviceContext_ClearRenderTargetView(g_ctx, t.rtv, black);
    ID3D11DeviceContext_IASetPrimitiveTopology(g_ctx, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D11DeviceContext_VSSetShader(g_ctx, vs, NULL, 0);
    ID3D11DeviceContext_PSSetShader(g_ctx, ps, NULL, 0);
    ID3D11DeviceContext_DrawInstanced(g_ctx, 6, 2, 0, 0);

    CHECK_HR(read_pixels(t.tex, 32, 32, img), "read_pixels");
    res = (px_is(img, 32, 8, 16, 255, 0, 0, 255, 2, "instance 0 (left)") &&
           px_is(img, 32, 24, 16, 0, 255, 0, 255, 2, "instance 1 (right)")) ? R_PASS : R_FAIL;
done:
    SAFE_RELEASE(ps); SAFE_RELEASE(vs);
    target_release(&t);
    return res;
}

/* 動態常數緩衝區：Map(WRITE_DISCARD) 兩次不同顏色，各自畫到不同 target，驗證 buffer renaming */
static Result test_dynamic_cb(void)
{
    Result res = R_FAIL;
    Target a, b;
    ID3D11VertexShader *vs = NULL;
    ID3D11PixelShader *ps = NULL;
    ID3D11Buffer *cb = NULL;
    D3D11_MAPPED_SUBRESOURCE map;
    CBData d;
    BYTE img[16 * 16 * 4];

    memset(&a, 0, sizeof(a)); memset(&b, 0, sizeof(b));
    CHECK_SHADER(make_vs(SRC_CB, "vs_cb", &vs));
    CHECK_SHADER(make_ps(SRC_CB, "ps_cb", &ps));
    CHECK_HR(target_create(&a, 16, 16, 1, FALSE), "target_create(a)");
    CHECK_HR(target_create(&b, 16, 16, 1, FALSE), "target_create(b)");
    CHECK_HR(make_cb(sizeof(CBData), D3D11_USAGE_DYNAMIC, NULL, &cb), "CreateBuffer(dynamic)");

    memset(&d, 0, sizeof(d)); d.color[1] = 1; d.color[3] = 1;   /* 綠 → a */
    CHECK_HR(ID3D11DeviceContext_Map(g_ctx, (ID3D11Resource *)cb, 0, D3D11_MAP_WRITE_DISCARD, 0, &map), "Map#1");
    memcpy(map.pData, &d, sizeof(d));
    ID3D11DeviceContext_Unmap(g_ctx, (ID3D11Resource *)cb, 0);
    bind_target(g_ctx, &a, NULL);
    draw_cb(g_ctx, vs, ps, cb);

    memset(&d, 0, sizeof(d)); d.color[2] = 1; d.color[3] = 1;   /* 藍 → b（不可影響 a） */
    CHECK_HR(ID3D11DeviceContext_Map(g_ctx, (ID3D11Resource *)cb, 0, D3D11_MAP_WRITE_DISCARD, 0, &map), "Map#2");
    memcpy(map.pData, &d, sizeof(d));
    ID3D11DeviceContext_Unmap(g_ctx, (ID3D11Resource *)cb, 0);
    bind_target(g_ctx, &b, NULL);
    draw_cb(g_ctx, vs, ps, cb);

    CHECK_HR(read_pixels(a.tex, 16, 16, img), "read_pixels(a)");
    if (!px_is(img, 16, 8, 8, 0, 255, 0, 255, 2, "first draw (green)")) goto done;
    CHECK_HR(read_pixels(b.tex, 16, 16, img), "read_pixels(b)");
    res = px_is(img, 16, 8, 8, 0, 0, 255, 255, 2, "second draw (blue)") ? R_PASS : R_FAIL;
done:
    SAFE_RELEASE(cb); SAFE_RELEASE(ps); SAFE_RELEASE(vs);
    target_release(&b); target_release(&a);
    return res;
}

/* 兩階段：紅色畫到 A（RT+SRV），再取樣 A 畫到 B */
static Result test_render_to_texture(void)
{
    Result res = R_FAIL;
    Target a, b;
    ID3D11VertexShader *vs_cb = NULL, *vs_full = NULL;
    ID3D11PixelShader *ps_cb = NULL, *ps_tex = NULL;
    ID3D11SamplerState *smp = NULL;
    ID3D11Buffer *cb = NULL;
    ID3D11RenderTargetView *null_rtv = NULL;
    ID3D11ShaderResourceView *null_srv = NULL;
    D3D11_SAMPLER_DESC sdsc;
    CBData d;
    BYTE img[16 * 16 * 4];

    memset(&a, 0, sizeof(a)); memset(&b, 0, sizeof(b));
    CHECK_SHADER(make_vs(SRC_CB, "vs_cb", &vs_cb));
    CHECK_SHADER(make_ps(SRC_CB, "ps_cb", &ps_cb));
    CHECK_SHADER(make_vs(SRC_TEX, "vs_full", &vs_full));
    CHECK_SHADER(make_ps(SRC_TEX, "ps_tex", &ps_tex));
    CHECK_HR(target_create(&a, 16, 16, 1, TRUE), "target_create(a)");
    CHECK_HR(target_create(&b, 16, 16, 1, FALSE), "target_create(b)");
    memset(&d, 0, sizeof(d)); d.color[0] = 1; d.color[2] = 0.5f; d.color[3] = 1;
    CHECK_HR(make_cb(sizeof(d), D3D11_USAGE_DEFAULT, &d, &cb), "CreateBuffer(cb)");
    memset(&sdsc, 0, sizeof(sdsc));
    sdsc.Filter = D3D11_FILTER_MIN_MAG_MIP_POINT;
    sdsc.AddressU = sdsc.AddressV = sdsc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    sdsc.MaxLOD = D3D11_FLOAT32_MAX;
    CHECK_HR(ID3D11Device_CreateSamplerState(g_dev, &sdsc, &smp), "CreateSamplerState");

    bind_target(g_ctx, &a, NULL);
    draw_cb(g_ctx, vs_cb, ps_cb, cb);
    /* 解除 A 的 RT 綁定後，才能當 SRV 使用 */
    ID3D11DeviceContext_OMSetRenderTargets(g_ctx, 1, &null_rtv, NULL);

    bind_target(g_ctx, &b, NULL);
    ID3D11DeviceContext_VSSetShader(g_ctx, vs_full, NULL, 0);
    ID3D11DeviceContext_PSSetShader(g_ctx, ps_tex, NULL, 0);
    ID3D11DeviceContext_PSSetShaderResources(g_ctx, 0, 1, &a.srv);
    ID3D11DeviceContext_PSSetSamplers(g_ctx, 0, 1, &smp);
    ID3D11DeviceContext_Draw(g_ctx, 3, 0);
    ID3D11DeviceContext_PSSetShaderResources(g_ctx, 0, 1, &null_srv);

    CHECK_HR(read_pixels(b.tex, 16, 16, img), "read_pixels");
    res = px_is(img, 16, 8, 8, 255, 0, 128, 255, 2, "sampled from texture A") ? R_PASS : R_FAIL;
done:
    SAFE_RELEASE(smp); SAFE_RELEASE(cb);
    SAFE_RELEASE(ps_tex); SAFE_RELEASE(vs_full); SAFE_RELEASE(ps_cb); SAFE_RELEASE(vs_cb);
    target_release(&b); target_release(&a);
    return res;
}

/* Compute shader：256 個執行緒寫入 buf[i] = i*i + 1
 * 使用 typed RWBuffer<uint>（R32_UINT UAV）：Wine 的 HLSL 編譯器（vkd3d）尚未實作
 * structured buffer 寫入；遊戲出貨的是預編譯 bytecode，不受此限制。 */
static Result test_compute(void)
{
    Result res = R_FAIL;
    ID3D11ComputeShader *cs = NULL;
    ID3D11Buffer *buf = NULL, *staging = NULL;
    ID3D11UnorderedAccessView *uav = NULL, *null_uav = NULL;
    D3D11_BUFFER_DESC bd;
    D3D11_UNORDERED_ACCESS_VIEW_DESC ud;
    D3D11_MAPPED_SUBRESOURCE map;
    UINT i;
    enum { N = 256 };

    CHECK_SHADER(make_cs(SRC_CS, "cs_main", &cs));
    memset(&bd, 0, sizeof(bd));
    bd.ByteWidth = N * 4; bd.Usage = D3D11_USAGE_DEFAULT; bd.BindFlags = D3D11_BIND_UNORDERED_ACCESS;
    CHECK_HR(ID3D11Device_CreateBuffer(g_dev, &bd, NULL, &buf), "CreateBuffer(UAV)");
    memset(&ud, 0, sizeof(ud));
    ud.Format = DXGI_FORMAT_R32_UINT; ud.ViewDimension = D3D11_UAV_DIMENSION_BUFFER; ud.Buffer.NumElements = N;
    CHECK_HR(ID3D11Device_CreateUnorderedAccessView(g_dev, (ID3D11Resource *)buf, &ud, &uav), "CreateUAV");
    memset(&bd, 0, sizeof(bd));
    bd.ByteWidth = N * 4; bd.Usage = D3D11_USAGE_STAGING; bd.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    CHECK_HR(ID3D11Device_CreateBuffer(g_dev, &bd, NULL, &staging), "CreateBuffer(staging)");

    ID3D11DeviceContext_CSSetShader(g_ctx, cs, NULL, 0);
    ID3D11DeviceContext_CSSetUnorderedAccessViews(g_ctx, 0, 1, &uav, NULL);
    ID3D11DeviceContext_Dispatch(g_ctx, N / 64, 1, 1);
    ID3D11DeviceContext_CSSetUnorderedAccessViews(g_ctx, 0, 1, &null_uav, NULL);
    ID3D11DeviceContext_CopyResource(g_ctx, (ID3D11Resource *)staging, (ID3D11Resource *)buf);

    CHECK_HR(ID3D11DeviceContext_Map(g_ctx, (ID3D11Resource *)staging, 0, D3D11_MAP_READ, 0, &map), "Map");
    res = R_PASS;
    for (i = 0; i < N; i++) {
        UINT v = ((const UINT *)map.pData)[i];
        if (v != i * i + 1) { set_detail("buf[%u] = %u, expected %u", i, v, i * i + 1); res = R_FAIL; break; }
    }
    ID3D11DeviceContext_Unmap(g_ctx, (ID3D11Resource *)staging, 0);
done:
    SAFE_RELEASE(staging); SAFE_RELEASE(uav); SAFE_RELEASE(buf); SAFE_RELEASE(cs);
    return res;
}

/* Geometry shader：一個點 → 全螢幕三角形（Metal 無原生 GS，觀察轉譯層的模擬） */
static Result test_geometry_shader(void)
{
    Result res = R_FAIL;
    Target t;
    ID3D11VertexShader *vs = NULL;
    ID3D11GeometryShader *gs = NULL;
    ID3D11PixelShader *ps = NULL;
    BYTE img[16 * 16 * 4];
    static const float black[4] = { 0, 0, 0, 1 };

    memset(&t, 0, sizeof(t));
    CHECK_SHADER(make_vs(SRC_GS, "vs_point", &vs));
    CHECK_SHADER(make_gs(SRC_GS, "gs_main", &gs));
    CHECK_SHADER(make_ps(SRC_GS, "ps_magenta", &ps));
    CHECK_HR(target_create(&t, 16, 16, 1, FALSE), "target_create");

    bind_target(g_ctx, &t, NULL);
    ID3D11DeviceContext_ClearRenderTargetView(g_ctx, t.rtv, black);
    ID3D11DeviceContext_IASetPrimitiveTopology(g_ctx, D3D11_PRIMITIVE_TOPOLOGY_POINTLIST);
    ID3D11DeviceContext_VSSetShader(g_ctx, vs, NULL, 0);
    ID3D11DeviceContext_GSSetShader(g_ctx, gs, NULL, 0);
    ID3D11DeviceContext_PSSetShader(g_ctx, ps, NULL, 0);
    ID3D11DeviceContext_Draw(g_ctx, 1, 0);
    ID3D11DeviceContext_GSSetShader(g_ctx, NULL, NULL, 0);

    CHECK_HR(read_pixels(t.tex, 16, 16, img), "read_pixels");
    res = px_is(img, 16, 8, 8, 255, 0, 255, 255, 2, "GS-expanded triangle") ? R_PASS : R_FAIL;
done:
    SAFE_RELEASE(ps); SAFE_RELEASE(gs); SAFE_RELEASE(vs);
    target_release(&t);
    return res;
}

static Result test_tessellation(void)
{
    Result res = R_FAIL;
    Target t;
    ID3D11VertexShader *vs = NULL;
    ID3D11HullShader *hs = NULL;
    ID3D11DomainShader *ds = NULL;
    ID3D11PixelShader *ps = NULL;
    BYTE img[16 * 16 * 4];
    static const float black[4] = { 0, 0, 0, 1 };

    memset(&t, 0, sizeof(t));
    CHECK_SHADER(make_vs(SRC_TESS, "vs_tess", &vs));
    CHECK_SHADER(make_hs(SRC_TESS, "hs_main", &hs));
    CHECK_SHADER(make_ds(SRC_TESS, "ds_main", &ds));
    CHECK_SHADER(make_ps(SRC_TESS, "ps_cyan", &ps));
    CHECK_HR(target_create(&t, 16, 16, 1, FALSE), "target_create");

    bind_target(g_ctx, &t, NULL);
    ID3D11DeviceContext_ClearRenderTargetView(g_ctx, t.rtv, black);
    ID3D11DeviceContext_IASetPrimitiveTopology(g_ctx, D3D11_PRIMITIVE_TOPOLOGY_3_CONTROL_POINT_PATCHLIST);
    ID3D11DeviceContext_VSSetShader(g_ctx, vs, NULL, 0);
    ID3D11DeviceContext_HSSetShader(g_ctx, hs, NULL, 0);
    ID3D11DeviceContext_DSSetShader(g_ctx, ds, NULL, 0);
    ID3D11DeviceContext_PSSetShader(g_ctx, ps, NULL, 0);
    ID3D11DeviceContext_Draw(g_ctx, 3, 0);
    ID3D11DeviceContext_HSSetShader(g_ctx, NULL, NULL, 0);
    ID3D11DeviceContext_DSSetShader(g_ctx, NULL, NULL, 0);

    CHECK_HR(read_pixels(t.tex, 16, 16, img), "read_pixels");
    res = px_is(img, 16, 8, 8, 0, 255, 255, 255, 2, "tessellated patch") ? R_PASS : R_FAIL;
done:
    SAFE_RELEASE(ps); SAFE_RELEASE(ds); SAFE_RELEASE(hs); SAFE_RELEASE(vs);
    target_release(&t);
    return res;
}

/* Stream output：VS 的 SV_Position 經 SO 寫入 buffer（3 個頂點 × float4） */
static Result test_stream_output(void)
{
    Result res = R_FAIL;
    ID3DBlob *vs_blob = NULL;
    ID3D11VertexShader *vs = NULL;
    ID3D11GeometryShader *gs_so = NULL;
    ID3D11Buffer *so = NULL, *staging = NULL, *null_buf = NULL;
    Target t;
    D3D11_BUFFER_DESC bd;
    D3D11_MAPPED_SUBRESOURCE map;
    UINT offset = 0, stride = 16, i;
    HRESULT hr;
    static const D3D11_SO_DECLARATION_ENTRY decl[] = { { 0, "SV_Position", 0, 0, 4, 0 } };

    memset(&t, 0, sizeof(t));
    hr = compile(SRC_SO, "vs_so", "vs_5_0", &vs_blob);
    if (hr == WSM_E_COMPILE) return R_SKIP;
    CHECK_HR(ID3D11Device_CreateVertexShader(g_dev, ID3D10Blob_GetBufferPointer(vs_blob),
                                             ID3D10Blob_GetBufferSize(vs_blob), NULL, &vs), "CreateVertexShader");
    /* 以 VS bytecode 建立僅做 stream output 的 GS（D3D11 允許） */
    CHECK_HR(ID3D11Device_CreateGeometryShaderWithStreamOutput(g_dev, ID3D10Blob_GetBufferPointer(vs_blob),
             ID3D10Blob_GetBufferSize(vs_blob), decl, 1, &stride, 1, D3D11_SO_NO_RASTERIZED_STREAM, NULL, &gs_so),
             "CreateGeometryShaderWithStreamOutput");

    memset(&bd, 0, sizeof(bd));
    bd.ByteWidth = 3 * 16; bd.Usage = D3D11_USAGE_DEFAULT; bd.BindFlags = D3D11_BIND_STREAM_OUTPUT;
    CHECK_HR(ID3D11Device_CreateBuffer(g_dev, &bd, NULL, &so), "CreateBuffer(SO)");
    memset(&bd, 0, sizeof(bd));
    bd.ByteWidth = 3 * 16; bd.Usage = D3D11_USAGE_STAGING; bd.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    CHECK_HR(ID3D11Device_CreateBuffer(g_dev, &bd, NULL, &staging), "CreateBuffer(staging)");

    /* 綁定 render target：Metal 的 render pass 需要附件；遊戲在 SO 時通常也綁著 RT */
    CHECK_HR(target_create(&t, 16, 16, 1, FALSE), "target_create");
    bind_target(g_ctx, &t, NULL);
    ID3D11DeviceContext_IASetPrimitiveTopology(g_ctx, D3D11_PRIMITIVE_TOPOLOGY_POINTLIST);
    ID3D11DeviceContext_VSSetShader(g_ctx, vs, NULL, 0);
    ID3D11DeviceContext_GSSetShader(g_ctx, gs_so, NULL, 0);
    ID3D11DeviceContext_PSSetShader(g_ctx, NULL, NULL, 0);
    ID3D11DeviceContext_SOSetTargets(g_ctx, 1, &so, &offset);
    ID3D11DeviceContext_Draw(g_ctx, 3, 0);
    ID3D11DeviceContext_SOSetTargets(g_ctx, 1, &null_buf, &offset);
    ID3D11DeviceContext_GSSetShader(g_ctx, NULL, NULL, 0);
    ID3D11DeviceContext_CopyResource(g_ctx, (ID3D11Resource *)staging, (ID3D11Resource *)so);

    CHECK_HR(ID3D11DeviceContext_Map(g_ctx, (ID3D11Resource *)staging, 0, D3D11_MAP_READ, 0, &map), "Map");
    res = R_PASS;
    for (i = 0; i < 3; i++) {
        const float *v = (const float *)map.pData + i * 4;
        float ex = i * 0.25f, ey = i * 0.5f;
        if (v[0] != ex || v[1] != ey || v[2] != 0.5f || v[3] != 1.0f) {
            set_detail("vertex %u = (%g,%g,%g,%g), expected (%g,%g,0.5,1)", i, v[0], v[1], v[2], v[3], ex, ey);
            res = R_FAIL; break;
        }
    }
    ID3D11DeviceContext_Unmap(g_ctx, (ID3D11Resource *)staging, 0);
done:
    SAFE_RELEASE(staging); SAFE_RELEASE(so); SAFE_RELEASE(gs_so); SAFE_RELEASE(vs); SAFE_RELEASE(vs_blob);
    target_release(&t);
    return res;
}

/* Deferred context：錄製 clear(綠) + draw(紅) → FinishCommandList → 在 immediate context 執行 */
static Result test_deferred_context(void)
{
    Result res = R_FAIL;
    Target t;
    ID3D11DeviceContext *def = NULL;
    ID3D11CommandList *cl = NULL;
    ID3D11VertexShader *vs = NULL;
    ID3D11PixelShader *ps = NULL;
    ID3D11Buffer *cb = NULL;
    CBData d;
    BYTE img[16 * 16 * 4];
    static const float green[4] = { 0, 1, 0, 1 };

    memset(&t, 0, sizeof(t));
    CHECK_SHADER(make_vs(SRC_CB, "vs_cb", &vs));
    CHECK_SHADER(make_ps(SRC_CB, "ps_cb", &ps));
    CHECK_HR(target_create(&t, 16, 16, 1, FALSE), "target_create");
    memset(&d, 0, sizeof(d)); d.color[0] = 1; d.color[3] = 1;
    CHECK_HR(make_cb(sizeof(d), D3D11_USAGE_DEFAULT, &d, &cb), "CreateBuffer(cb)");
    CHECK_HR(ID3D11Device_CreateDeferredContext(g_dev, 0, &def), "CreateDeferredContext");

    bind_target(def, &t, NULL);
    ID3D11DeviceContext_ClearRenderTargetView(def, t.rtv, green);
    draw_cb(def, vs, ps, cb);
    CHECK_HR(ID3D11DeviceContext_FinishCommandList(def, FALSE, &cl), "FinishCommandList");
    ID3D11DeviceContext_ExecuteCommandList(g_ctx, cl, FALSE);

    CHECK_HR(read_pixels(t.tex, 16, 16, img), "read_pixels");
    res = px_is(img, 16, 8, 8, 255, 0, 0, 255, 2, "deferred draw (red over green)") ? R_PASS : R_FAIL;
done:
    SAFE_RELEASE(cl); SAFE_RELEASE(def); SAFE_RELEASE(cb); SAFE_RELEASE(ps); SAFE_RELEASE(vs);
    target_release(&t);
    return res;
}

/* BC1 壓縮貼圖：單一 4x4 block，color0 = color1 = 純紅（RGB565 0xF800），索引全 0 */
static Result test_bc1(void)
{
    Result res = R_FAIL;
    Target t;
    ID3D11Texture2D *tex = NULL;
    ID3D11ShaderResourceView *srv = NULL;
    ID3D11SamplerState *smp = NULL;
    ID3D11VertexShader *vs = NULL;
    ID3D11PixelShader *ps = NULL;
    D3D11_TEXTURE2D_DESC td;
    D3D11_SUBRESOURCE_DATA sd;
    D3D11_SAMPLER_DESC sdsc;
    UINT support = 0;
    static const BYTE block[8] = { 0x00, 0xF8, 0x00, 0xF8, 0, 0, 0, 0 };
    BYTE img[16 * 16 * 4];

    memset(&t, 0, sizeof(t));
    if (FAILED(ID3D11Device_CheckFormatSupport(g_dev, DXGI_FORMAT_BC1_UNORM, &support)) ||
        !(support & D3D11_FORMAT_SUPPORT_TEXTURE2D)) {
        set_detail("BC1_UNORM not supported");
        return R_SKIP;
    }
    CHECK_SHADER(make_vs(SRC_TEX, "vs_full", &vs));
    CHECK_SHADER(make_ps(SRC_TEX, "ps_tex", &ps));
    CHECK_HR(target_create(&t, 16, 16, 1, FALSE), "target_create");

    memset(&td, 0, sizeof(td));
    td.Width = 4; td.Height = 4; td.MipLevels = 1; td.ArraySize = 1;
    td.Format = DXGI_FORMAT_BC1_UNORM; td.SampleDesc.Count = 1;
    td.Usage = D3D11_USAGE_IMMUTABLE; td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    sd.pSysMem = block; sd.SysMemPitch = 8; sd.SysMemSlicePitch = 0;
    CHECK_HR(ID3D11Device_CreateTexture2D(g_dev, &td, &sd, &tex), "CreateTexture2D(BC1)");
    CHECK_HR(ID3D11Device_CreateShaderResourceView(g_dev, (ID3D11Resource *)tex, NULL, &srv), "CreateSRV");
    memset(&sdsc, 0, sizeof(sdsc));
    sdsc.Filter = D3D11_FILTER_MIN_MAG_MIP_POINT;
    sdsc.AddressU = sdsc.AddressV = sdsc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    sdsc.MaxLOD = D3D11_FLOAT32_MAX;
    CHECK_HR(ID3D11Device_CreateSamplerState(g_dev, &sdsc, &smp), "CreateSamplerState");

    bind_target(g_ctx, &t, NULL);
    ID3D11DeviceContext_IASetPrimitiveTopology(g_ctx, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D11DeviceContext_VSSetShader(g_ctx, vs, NULL, 0);
    ID3D11DeviceContext_PSSetShader(g_ctx, ps, NULL, 0);
    ID3D11DeviceContext_PSSetShaderResources(g_ctx, 0, 1, &srv);
    ID3D11DeviceContext_PSSetSamplers(g_ctx, 0, 1, &smp);
    ID3D11DeviceContext_Draw(g_ctx, 3, 0);

    CHECK_HR(read_pixels(t.tex, 16, 16, img), "read_pixels");
    res = px_is(img, 16, 8, 8, 255, 0, 0, 255, 4, "BC1 red block") ? R_PASS : R_FAIL;
done:
    SAFE_RELEASE(smp); SAFE_RELEASE(srv); SAFE_RELEASE(tex); SAFE_RELEASE(ps); SAFE_RELEASE(vs);
    target_release(&t);
    return res;
}

/* 遮擋查詢：全螢幕繪製 32x32 → 樣本數應為 1024 */
static Result test_occlusion_query(void)
{
    Result res = R_FAIL;
    Target t;
    ID3D11Query *q = NULL;
    ID3D11VertexShader *vs = NULL;
    ID3D11PixelShader *ps = NULL;
    ID3D11Buffer *cb = NULL;
    D3D11_QUERY_DESC qd;
    UINT64 samples = 0;
    CBData d;
    HRESULT hr;
    int spins;

    memset(&t, 0, sizeof(t));
    CHECK_SHADER(make_vs(SRC_CB, "vs_cb", &vs));
    CHECK_SHADER(make_ps(SRC_CB, "ps_cb", &ps));
    CHECK_HR(target_create(&t, 32, 32, 1, FALSE), "target_create");
    memset(&d, 0, sizeof(d)); d.color[3] = 1;
    CHECK_HR(make_cb(sizeof(d), D3D11_USAGE_DEFAULT, &d, &cb), "CreateBuffer(cb)");
    qd.Query = D3D11_QUERY_OCCLUSION; qd.MiscFlags = 0;
    CHECK_HR(ID3D11Device_CreateQuery(g_dev, &qd, &q), "CreateQuery");

    bind_target(g_ctx, &t, NULL);
    ID3D11DeviceContext_Begin(g_ctx, (ID3D11Asynchronous *)q);
    draw_cb(g_ctx, vs, ps, cb);
    ID3D11DeviceContext_End(g_ctx, (ID3D11Asynchronous *)q);

    /* 輪詢結果，最多約 2 秒 */
    for (spins = 0; spins < 2000; spins++) {
        hr = ID3D11DeviceContext_GetData(g_ctx, (ID3D11Asynchronous *)q, &samples, sizeof(samples), 0);
        if (hr == S_OK) break;
        if (FAILED(hr)) { set_detail("GetData hr=0x%08lx", (unsigned long)hr); goto done; }
        Sleep(1);
    }
    if (hr != S_OK) { set_detail("GetData timed out"); goto done; }
    if (samples == 32 * 32) { set_detail("samples=%llu", (unsigned long long)samples); res = R_PASS; }
    else set_detail("samples=%llu, expected 1024", (unsigned long long)samples);
done:
    SAFE_RELEASE(q); SAFE_RELEASE(cb); SAFE_RELEASE(ps); SAFE_RELEASE(vs);
    target_release(&t);
    return res;
}

/* ========================================================================== */
/* 主程式                                                                     */
/* ========================================================================== */

typedef struct { const char *name; Result (*fn)(void); } TestCase;

static const TestCase TESTS[] = {
    { "clear",             test_clear },
    { "texture",           test_texture },
    { "depth",             test_depth },
    { "blend",             test_blend },
    { "msaa4x",            test_msaa },
    { "instancing",        test_instancing },
    { "dynamic_cb",        test_dynamic_cb },
    { "render_to_texture", test_render_to_texture },
    { "compute",           test_compute },
    { "geometry_shader",   test_geometry_shader },
    { "tessellation",      test_tessellation },
    { "stream_output",     test_stream_output },
    { "deferred_context",  test_deferred_context },
    { "bc1_texture",       test_bc1 },
    { "occlusion_query",   test_occlusion_query },
};

static void print_adapter(void)
{
    IDXGIDevice *dxgi = NULL;
    IDXGIAdapter *adapter = NULL;
    DXGI_ADAPTER_DESC desc;
    if (SUCCEEDED(ID3D11Device_QueryInterface(g_dev, &IID_IDXGIDevice, (void **)&dxgi)) &&
        SUCCEEDED(IDXGIDevice_GetAdapter(dxgi, &adapter)) && SUCCEEDED(IDXGIAdapter_GetDesc(adapter, &desc)))
        printf("adapter=%ls\n", desc.Description);
    SAFE_RELEASE(adapter);
    SAFE_RELEASE(dxgi);
}

int main(int argc, char **argv)
{
    static const D3D_FEATURE_LEVEL levels[] = { D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0 };
    D3D_FEATURE_LEVEL fl = 0;
    D3D11_RASTERIZER_DESC rd;
    LARGE_INTEGER freq, t0, t1;
    const char *only = argc > 1 ? argv[1] : NULL;   /* 可選：只跑指定名稱的測試 */
    int pass = 0, fail = 0, skip = 0;
    size_t i;
    HRESULT hr;

    hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, levels, ARRAYSIZE(levels),
                           D3D11_SDK_VERSION, &g_dev, &fl, &g_ctx);
    if (FAILED(hr)) {
        printf("error=D3D11CreateDevice(FL>=11_0) hr=0x%08lx\n", (unsigned long)hr);
        return 100;
    }
    printf("feature_level=0x%x\n", (unsigned)fl);
    print_adapter();

    memset(&rd, 0, sizeof(rd));
    rd.FillMode = D3D11_FILL_SOLID;
    rd.CullMode = D3D11_CULL_NONE;          /* 測試不依賴頂點環繞方向 */
    rd.DepthClipEnable = TRUE;
    rd.MultisampleEnable = TRUE;
    if (FAILED(hr = ID3D11Device_CreateRasterizerState(g_dev, &rd, &g_rs))) {
        printf("error=CreateRasterizerState hr=0x%08lx\n", (unsigned long)hr);
        return 100;
    }

    QueryPerformanceFrequency(&freq);
    for (i = 0; i < ARRAYSIZE(TESTS); i++) {
        Result r;
        if (only && strcmp(only, TESTS[i].name)) continue;
        g_detail[0] = 0;
        ID3D11DeviceContext_ClearState(g_ctx);   /* 每個測試從乾淨狀態開始 */
        QueryPerformanceCounter(&t0);
        r = TESTS[i].fn();
        ID3D11DeviceContext_Flush(g_ctx);
        QueryPerformanceCounter(&t1);
        printf("test=%s result=%s ms=%.1f detail=%s\n", TESTS[i].name,
               r == R_PASS ? "PASS" : r == R_FAIL ? "FAIL" : "SKIP",
               (double)(t1.QuadPart - t0.QuadPart) * 1000.0 / (double)freq.QuadPart, g_detail);
        fflush(stdout);
        if (r == R_PASS) pass++; else if (r == R_FAIL) fail++; else skip++;
    }
    printf("summary pass=%d fail=%d skip=%d\n", pass, fail, skip);

    ID3D11DeviceContext_ClearState(g_ctx);
    SAFE_RELEASE(g_rs);
    SAFE_RELEASE(g_ctx);
    SAFE_RELEASE(g_dev);
    return fail;
}
