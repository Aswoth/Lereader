#include <metal_stdlib>
using namespace metal;

// 爱阅记（iReadNote 3.6.1）圆柱卷曲着色器的 Metal 移植。
//
// 唯一依据是 IPA 里明文的 8 个 GLSL 文件（Front/Back/NextPage/NextPageNoTexture
// 各一对顶点 + 片元着色器）。移植原则：数学和常数一个字不改——
// 圆柱参数 u_cylinderPosition / u_cylinderDirection / u_cylinderRadius、
// 前页顶点着色器的三段逻辑、片元里的 0.4/0.6、0.5/0.8、0.35/0.8 全部原样。
// 唯一改动是语言本身：GLSL 的 attribute/varying/uniform/texture2D 换成
// Metal 的 [[stage_in]]/[[buffer]]/[[texture]]，gl_Position 换成 [[position]]。
//
// 坐标约定（CPU 侧 MetalPageCurlRenderer 与这里一致）：
// - 页面坐标是 UIKit 式：x ∈ [0, W] 从左到右，y ∈ [0, H] 从上到下，z 朝上。
// - 纹理坐标 = (x/W, y/H)；贴图由 MTKTextureLoader 从 UIImage 建，
//   v=0 是图片顶行，与页面顶对齐。
// - u_cylinderDirection 是卷轴方向（折线方向）；n = (dir.y, -dir.x) 指向
//   「还没卷起的那一边」。d = dot(顶点 - 圆柱点, n) 是顶点到卷轴的垂距。
// - 三段：d<0 的区域原样不动（这就是正文拖动时纹丝不动的原因）；
//   0<d<πR 裹在圆柱上；d>πR 翻过去平铺在 z=2R 处。
// - MVP 由 CPU 侧传入：正交投影，x∈[0,W]→[-1,1]、y∈[0,H]→[1,-1]（y 翻转）、
//   z∈[-10, 4R]→深度 [1,0]（z 越大离镜头越近）。

// MARK: - 公共结构

struct CurlUniforms {
    float4x4 mvp;
    float2 cylinderPosition;
    float2 cylinderDirection;
    float radius;
};

struct PageVertexIn {
    float2 position [[attribute(0)]];
    float2 texCoord [[attribute(1)]];
};

constant float kCurlPi = 3.14159265358979323846f;

// 前页 / 背面 / 下一页共用的圆柱变形（FrontVertexShader.glsl 与
// BackVertexShader.glsl 的顶点部分逐字一致）。
struct CurlDeform {
    float4 position;
    float3 normal;
};

CurlDeform curlDeform(float2 pos, CurlUniforms u) {
    float2 n = float2(u.cylinderDirection.y, -u.cylinderDirection.x);
    float2 w = pos - u.cylinderPosition;
    float d = dot(w, n);

    float2 dv = n * (2.0f * d - kCurlPi * u.radius);
    float dr = d / u.radius; // projection angle
    float s = sin(dr);
    float c = cos(dr);
    float2 proj = pos - n * d; // projection of vertex on the cylinder axis projected on the xy plane
    float3 center = float3(proj, u.radius);

    float br1 = clamp(sign(d), 0.0f, 1.0f); // d > 0.0
    float br2 = clamp(sign(d - kCurlPi * u.radius), 0.0f, 1.0f); // d > M_PI*u_cylinderRadius

    float3 vProj = float3(s * n.x, s * n.y, 1.0f - c) * u.radius;
    vProj.xy += proj;
    float4 v = mix(float4(pos, 0.0f, 1.0f), float4(vProj, 1.0f), br1);
    v = mix(v, float4(pos - dv, 2.0f * u.radius, 1.0f), br2);

    float3 normal = mix(float3(0.0f, 0.0f, 1.0f), (center - v.xyz) / u.radius, br1);
    normal = mix(normal, float3(0.0f, 0.0f, -1.0f), br2);

    CurlDeform out;
    out.position = v;
    out.normal = normal;
    return out;
}

// MARK: - 前页（FrontVertexShader.glsl / FrontFragmentShader.glsl）

struct FrontVertexOut {
    float4 position [[position]];
    float2 texCoord;
    float3 normal;
};

vertex FrontVertexOut front_vertex(PageVertexIn in [[stage_in]],
                                   constant CurlUniforms &u [[buffer(1)]]) {
    CurlDeform deformed = curlDeform(in.position, u);
    FrontVertexOut out;
    out.position = u.mvp * deformed.position;
    out.texCoord = in.texCoord;
    out.normal = deformed.normal;
    return out;
}

fragment float4 front_fragment(FrontVertexOut in [[stage_in]],
                               texture2d<float> s_tex [[texture(0)]],
                               sampler s_smp [[sampler(0)]]) {
    float4 color = s_tex.sample(s_smp, in.texCoord);
    float3 n = normalize(in.normal);
    return float4(color.rgb * n.z, color.a);
}

// MARK: - 背面（BackVertexShader.glsl / BackFragmentShader.glsl）

struct BackVertexOut {
    float4 position [[position]];
    float2 texCoord;
    float2 gradientTexCoord;
};

vertex BackVertexOut back_vertex(PageVertexIn in [[stage_in]],
                                 constant CurlUniforms &u [[buffer(1)]]) {
    CurlDeform deformed = curlDeform(in.position, u);
    BackVertexOut out;
    out.position = u.mvp * deformed.position;
    out.texCoord = in.texCoord;
    // modify by terry 2023-11-1（原代码按变形后位置算渐变坐标，已废弃）：
    out.gradientTexCoord = float2(in.texCoord.x, 0.5);
    return out;
}

fragment float4 back_fragment(BackVertexOut in [[stage_in]],
                              texture2d<float> s_tex [[texture(0)]],
                              texture2d<float> s_gradient [[texture(1)]],
                              sampler s_smp [[sampler(0)]]) {
    float4 color = s_tex.sample(s_smp, in.texCoord);
    float4 gradient = s_gradient.sample(s_smp, in.gradientTexCoord);
    return float4(color.rgb * (1.0 - gradient.a) + gradient.rgb, color.a); // premultiplied alpha
}

// MARK: - 下一页（NextPageVertexShader.glsl / NextPageFragmentShader.glsl）

struct NextPageVertexOut {
    float4 position [[position]];
    float2 texCoord;
    float2 pagePosition;
};

vertex NextPageVertexOut nextpage_vertex(PageVertexIn in [[stage_in]],
                                         constant CurlUniforms &u [[buffer(1)]]) {
    NextPageVertexOut out;
    out.position = u.mvp * float4(in.position, 0.0f, 1.0f);
    out.texCoord = in.texCoord;
    out.pagePosition = in.position;
    return out;
}

fragment float4 nextpage_fragment(NextPageVertexOut in [[stage_in]],
                                  texture2d<float> s_tex [[texture(0)]],
                                  sampler s_smp [[sampler(0)]],
                                  constant CurlUniforms &u [[buffer(1)]]) {
    float2 dir = float2(u.cylinderDirection.y, -u.cylinderDirection.x);
    float2 v = in.pagePosition - u.cylinderPosition;
    float d = dot(v, dir);
    float l = 0.4 + 0.6 * smoothstep(0.5, 0.8, d / (2.0 * u.radius));
    float3 diffuse = s_tex.sample(s_smp, in.texCoord).rgb;
    return float4(diffuse * l, 1.0);
}

// MARK: - 下一页上的阴影（NextPageNoTextureVertexShader.glsl / NextPageNoTextureFragmentShader.glsl）

fragment float4 shadow_fragment(NextPageVertexOut in [[stage_in]],
                                constant CurlUniforms &u [[buffer(1)]]) {
    float2 dir = float2(u.cylinderDirection.y, -u.cylinderDirection.x);
    float2 v = in.pagePosition - u.cylinderPosition;
    float d = dot(v, dir);
    float l = 0.6 - 0.6 * smoothstep(0.35, 0.8, d / (2.0 * u.radius));
    // float l = 0.6 - 0.6*smoothstep(0.5, 0.8, d/(2.0*u_cylinderRadius)); //默认（原文件注释，原值 0.35 已按爱阅记现行版）
    return float4(0.0, 0.0, 0.0, l);
}
