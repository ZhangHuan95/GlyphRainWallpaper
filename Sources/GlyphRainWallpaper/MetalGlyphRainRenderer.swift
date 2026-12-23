import AppKit
import CoreGraphics
import CoreText
import Foundation
import Metal
import QuartzCore
import simd

// MARK: - Shared GPU Structures (Byte-Exact Match with MSL)

private struct GlyphUniforms {
    var resolution: SIMD2<Float>
    var cellSize: SIMD2<Float>
    var atlasTexSize: SIMD2<Float>
    var rowStep: Float
    var padTop: Float
    var trailColor: SIMD4<Float>
    var headColor: SIMD4<Float>
    var accentColor: SIMD4<Float>
    var invBrightTail: Float
    var brightTailLength: Float
    var exposure: Float
    var colCount: UInt32
    var maxSteps: UInt32
    var passMode: UInt32
    var atlasCols: UInt32
    var padding: UInt32 = 0
}

private struct BlurUniforms {
    var dir: SIMD2<Float>
    var weight: Float
    var padding: Float = 0
}

private struct BgCompositeUniforms {
    var bgColor: SIMD4<Float>
    var scanColor: SIMD4<Float>
    var bloomGain: Float
    var scanGap: Float
    var scanOffset: Float
    var padding: Float = 0
}

// MARK: - Constants & Math Helpers

private enum GlyphRainConstants {
    static let baseGlyphs: [String] = Array(
        "アイウエオカキクケコサシスセソタチツテトナニヌネノハヒフヘホマミムメモヤユヨラリルレロワヲン0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ#$%&*+-/<>[]{}"
    ).map(String.init)
    static let rareGlyphs: [String] = Array("零壱弐参伍九").map(String.init)
    static let allGlyphs: [String] = baseGlyphs + rareGlyphs
    static let baseCount: Int = baseGlyphs.count
    static let rareCount: Int = rareGlyphs.count
    static let totalCount: Int = allGlyphs.count

    static let haloBlurByLevel: [Float] = [0, 1, 3, 7, 12, 19, 28, 39, 52, 68]
    static let haloAlphaByLevel: [Float] = [0, 0.08, 0.076, 0.071, 0.065, 0.059, 0.052, 0.046, 0.04, 0.035]
    static let curveLutSize: Int = 256

    static func stableNoise(_ index: Int, salt: Int) -> Double {
        let value = sin(Double(index) * 127.1 + Double(salt) * 311.7) * 43758.5453123
        return value - floor(value)
    }

    static func randomGlyphIndex() -> UInt8 {
        if Double.random(in: 0..<1) > 0.992 {
            return UInt8(baseCount + Int.random(in: 0..<rareCount))
        }
        return UInt8(Int.random(in: 0..<baseCount))
    }

    static func parseHexRGB(_ hex: String?) -> SIMD4<Float> {
        var raw = (hex ?? "#000000").trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix("#") {
            raw.removeFirst()
        }
        if raw.count == 3 {
            raw = raw.map { "\($0)\($0)" }.joined()
        }
        let intVal = Int(raw, radix: 16) ?? 0
        let r = Float((intVal >> 16) & 0xFF) / 255.0
        let g = Float((intVal >> 8) & 0xFF) / 255.0
        let b = Float(intVal & 0xFF) / 255.0
        return SIMD4<Float>(r, g, b, 1.0)
    }
}

// MARK: - Weak-Cached Shared GPU Resources (Zero Duplicate VRAM Across Monitors)

private final class WeakBox<T: AnyObject> {
    weak var value: T?
    init(_ value: T) {
        self.value = value
    }
}

@MainActor
final class GlyphAtlasResource {
    let fontSize: Int
    let texture: MTLTexture
    let atlasCols: Int
    let cellW: Int
    let cellH: Int
    let padTop: Int
    let atlasW: Int
    let atlasH: Int

    init?(device: MTLDevice, fontSize: Int) {
        self.fontSize = fontSize
        let atlasCols = 12
        let atlasRows = (GlyphRainConstants.totalCount + atlasCols - 1) / atlasCols
        let font = NSFont.monospacedSystemFont(ofSize: CGFloat(fontSize), weight: .bold)
        let ascent = ceil(font.ascender)
        let descent = ceil(abs(font.descender))
        let padTop = max(2, Int(ceil(Double(fontSize) * 0.1)))

        let fgColor = CGColor(gray: 1.0, alpha: 1.0)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: fgColor
        ]

        var lines: [CTLine] = []
        lines.reserveCapacity(GlyphRainConstants.totalCount)
        var widths: [CGFloat] = []
        widths.reserveCapacity(GlyphRainConstants.totalCount)
        var maxGlyphWidth: CGFloat = CGFloat(fontSize)

        for glyph in GlyphRainConstants.allGlyphs {
            let attrStr = NSAttributedString(string: glyph, attributes: attrs)
            let line = CTLineCreateWithAttributedString(attrStr)
            let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            lines.append(line)
            widths.append(w)
            if w > maxGlyphWidth {
                maxGlyphWidth = w
            }
        }

        let cellW = max(Int(ceil(Double(fontSize) * 1.08)) + 4, Int(ceil(maxGlyphWidth)) + 4)
        let cellH = max(Int(ceil(Double(fontSize) * 1.18)) + padTop * 2, Int(ascent + descent) + padTop * 2)
        let atlasW = atlasCols * cellW
        let atlasH = atlasRows * cellH

        // Single-channel 8-bit grayscale bitmap (1 byte/pixel = 4x smaller than RGBA8!)
        var pixels = [UInt8](repeating: 0, count: atlasW * atlasH)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let drawn: Bool = pixels.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let ctx = CGContext(
                      data: baseAddress,
                      width: atlasW,
                      height: atlasH,
                      bitsPerComponent: 8,
                      bytesPerRow: atlasW,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  )
            else {
                return false
            }

            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setAllowsFontSmoothing(false)
            ctx.setShouldSubpixelPositionFonts(true)
            ctx.textMatrix = .identity

            for i in 0..<lines.count {
                let gx = i % atlasCols
                let gy = i / atlasCols
                let drawX = CGFloat(gx * cellW) + (CGFloat(cellW) - widths[i]) * 0.5
                let drawY = CGFloat(atlasH) - (CGFloat(gy * cellH + padTop) + ascent)
                ctx.textPosition = CGPoint(x: drawX, y: drawY)
                CTLineDraw(lines[i], ctx)
            }
            return true
        }

        guard drawn else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: atlasW,
            height: atlasH,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = device.hasUnifiedMemory ? .shared : .managed

        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        pixels.withUnsafeBytes { rawBuffer in
            if let base = rawBuffer.baseAddress {
                texture.replace(
                    region: MTLRegionMake2D(0, 0, atlasW, atlasH),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: atlasW
                )
            }
        }

        self.texture = texture
        self.atlasCols = atlasCols
        self.cellW = cellW
        self.cellH = cellH
        self.padTop = padTop
        self.atlasW = atlasW
        self.atlasH = atlasH
    }
}

@MainActor
final class CurveLutResource {
    let brightTailLength: Int
    let texture: MTLTexture

    init?(device: MTLDevice, brightTailLength: Int) {
        self.brightTailLength = brightTailLength
        let size = GlyphRainConstants.curveLutSize
        var bytes = [UInt8](repeating: 255, count: size * 4)

        let highZone = max(1.0, round(Double(brightTailLength) * 0.4))
        let midZone = max(1.0, round(Double(brightTailLength) * 0.3))
        let lowZone = max(1.0, Double(brightTailLength) - highZone - midZone)

        for i in 0..<size {
            let gd = (Double(i) / Double(size - 1)) * Double(brightTailLength)
            let brightnessCurve: Double
            let colorBlend: Double
            if gd < highZone {
                let t = gd / highZone
                brightnessCurve = 0.76 + pow(1.0 - t, 0.65) * 0.24
                colorBlend = 0.72 + pow(1.0 - t, 0.8) * 0.28
            } else if gd < highZone + midZone {
                let t = (gd - highZone) / midZone
                brightnessCurve = 0.36 + pow(1.0 - t, 1.45) * 0.34
                colorBlend = 0.28 + pow(1.0 - t, 1.25) * 0.36
            } else {
                let t = (gd - highZone - midZone) / lowZone
                brightnessCurve = 0.12 + pow(1.0 - t, 2.4) * 0.2
                colorBlend = pow(1.0 - t, 2.2) * 0.22
            }
            let normHalo = pow(max(0.0, colorBlend), 0.8)
            let idx = i * 4
            bytes[idx] = UInt8(round(min(1.0, max(0.0, brightnessCurve)) * 255.0))
            bytes[idx + 1] = UInt8(round(min(1.0, max(0.0, colorBlend)) * 255.0))
            bytes[idx + 2] = UInt8(round(min(1.0, max(0.0, normHalo)) * 255.0))
            bytes[idx + 3] = 255
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: size,
            height: 1,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = device.hasUnifiedMemory ? .shared : .managed

        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        bytes.withUnsafeBytes { rawBuffer in
            if let base = rawBuffer.baseAddress {
                texture.replace(
                    region: MTLRegionMake2D(0, 0, size, 1),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: size * 4
                )
            }
        }
        self.texture = texture
    }
}

// MARK: - Shared Metal Device, Pipelines & Shaders (Single Instance Across All Screens)

@MainActor
final class GlyphRainMetalContext {
    static let shared: GlyphRainMetalContext? = GlyphRainMetalContext()

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let glyphSharpPipeline: MTLRenderPipelineState
    let glyphGlowPipeline: MTLRenderPipelineState
    let blurPipeline: MTLRenderPipelineState
    let bloomMergePipeline: MTLRenderPipelineState
    let bgCompositePipeline: MTLRenderPipelineState
    let linearSampler: MTLSamplerState

    private var atlasCache: [Int: WeakBox<GlyphAtlasResource>] = [:]
    private var curveLutCache: [Int: WeakBox<CurveLutResource>] = [:]

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue()
        else {
            return nil
        }

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        } catch {
            NSLog("GlyphRainWallpaper: failed to compile Metal shaders: \(error)")
            return nil
        }

        guard let glyphVS = library.makeFunction(name: "glyphVertex"),
              let glyphFS = library.makeFunction(name: "glyphFragment"),
              let fsVS = library.makeFunction(name: "fullscreenVertex"),
              let blurFS = library.makeFunction(name: "blurFragment"),
              let mergeFS = library.makeFunction(name: "bloomMergeFragment"),
              let bgFS = library.makeFunction(name: "bgCompositeFragment")
        else {
            return nil
        }

        do {
            // Sharp glyphs over BGRA8 backbuffer (standard source-over alpha blend)
            let sharpDesc = MTLRenderPipelineDescriptor()
            sharpDesc.vertexFunction = glyphVS
            sharpDesc.fragmentFunction = glyphFS
            sharpDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            sharpDesc.colorAttachments[0].isBlendingEnabled = true
            sharpDesc.colorAttachments[0].rgbBlendOperation = .add
            sharpDesc.colorAttachments[0].alphaBlendOperation = .add
            sharpDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            sharpDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            sharpDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            sharpDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            glyphSharpPipeline = try device.makeRenderPipelineState(descriptor: sharpDesc)

            // Glow glyphs into 1/4-res RGBA8 bloom buffer (additive SRC_ALPHA, ONE)
            let glowDesc = MTLRenderPipelineDescriptor()
            glowDesc.vertexFunction = glyphVS
            glowDesc.fragmentFunction = glyphFS
            glowDesc.colorAttachments[0].pixelFormat = .rgba8Unorm
            glowDesc.colorAttachments[0].isBlendingEnabled = true
            glowDesc.colorAttachments[0].rgbBlendOperation = .add
            glowDesc.colorAttachments[0].alphaBlendOperation = .add
            glowDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            glowDesc.colorAttachments[0].destinationRGBBlendFactor = .one
            glowDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            glowDesc.colorAttachments[0].destinationAlphaBlendFactor = .one
            glyphGlowPipeline = try device.makeRenderPipelineState(descriptor: glowDesc)

            // Separable 9-tap hardware-bilinear Gaussian blur on RGBA8 bloom FBOs
            let blurDesc = MTLRenderPipelineDescriptor()
            blurDesc.vertexFunction = fsVS
            blurDesc.fragmentFunction = blurFS
            blurDesc.colorAttachments[0].pixelFormat = .rgba8Unorm
            blurPipeline = try device.makeRenderPipelineState(descriptor: blurDesc)

            // Additive merge of 1/8-res wide bloom into 1/4-res tight bloom
            let mergeDesc = MTLRenderPipelineDescriptor()
            mergeDesc.vertexFunction = fsVS
            mergeDesc.fragmentFunction = mergeFS
            mergeDesc.colorAttachments[0].pixelFormat = .rgba8Unorm
            mergeDesc.colorAttachments[0].isBlendingEnabled = true
            mergeDesc.colorAttachments[0].rgbBlendOperation = .add
            mergeDesc.colorAttachments[0].sourceRGBBlendFactor = .one
            mergeDesc.colorAttachments[0].destinationRGBBlendFactor = .one
            mergeDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            mergeDesc.colorAttachments[0].destinationAlphaBlendFactor = .one
            bloomMergePipeline = try device.makeRenderPipelineState(descriptor: mergeDesc)

            // Single opaque fullscreen pass: background + pre-merged bloom + scanlines (zero clear, zero blend read)
            let bgDesc = MTLRenderPipelineDescriptor()
            bgDesc.vertexFunction = fsVS
            bgDesc.fragmentFunction = bgFS
            bgDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            bgCompositePipeline = try device.makeRenderPipelineState(descriptor: bgDesc)
        } catch {
            NSLog("GlyphRainWallpaper: failed to build Metal pipeline state: \(error)")
            return nil
        }

        let samplerDesc = MTLSamplerDescriptor()
        samplerDesc.minFilter = .linear
        samplerDesc.magFilter = .linear
        samplerDesc.sAddressMode = .clampToEdge
        samplerDesc.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: samplerDesc) else {
            return nil
        }

        self.device = device
        self.commandQueue = queue
        self.linearSampler = sampler
    }

    func atlas(for fontSize: Int) -> GlyphAtlasResource? {
        if let existing = atlasCache[fontSize]?.value {
            return existing
        }
        atlasCache = atlasCache.filter { $0.value.value != nil }
        guard let created = GlyphAtlasResource(device: device, fontSize: fontSize) else {
            return nil
        }
        atlasCache[fontSize] = WeakBox(created)
        return created
    }

    func curveLut(for brightTailLength: Int) -> CurveLutResource? {
        if let existing = curveLutCache[brightTailLength]?.value {
            return existing
        }
        curveLutCache = curveLutCache.filter { $0.value.value != nil }
        guard let created = CurveLutResource(device: device, brightTailLength: brightTailLength) else {
            return nil
        }
        curveLutCache[brightTailLength] = WeakBox(created)
        return created
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct GlyphUniforms {
        float2 resolution;
        float2 cellSize;
        float2 atlasTexSize;
        float rowStep;
        float padTop;
        float4 trailColor;
        float4 headColor;
        float4 accentColor;
        float invBrightTail;
        float brightTailLength;
        float exposure;
        uint colCount;
        uint maxSteps;
        uint passMode;
        uint atlasCols;
        uint padding;
    };

    struct BlurUniforms {
        float2 dir;
        float weight;
        float padding;
    };

    struct BgCompositeUniforms {
        float4 bgColor;
        float4 scanColor;
        float bloomGain;
        float scanGap;
        float scanOffset;
        float padding;
    };

    struct GlyphOut {
        float4 position [[position]];
        float2 uv;
        float4 color;
    };

    struct FullscreenOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex GlyphOut glyphVertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        constant GlyphUniforms &u [[buffer(0)]],
        device const float4 *columns [[buffer(1)]],
        device const uchar *grid [[buffer(2)]],
        texture2d<float> curveLut [[texture(0)]],
        sampler linearSampler [[sampler(0)]]
    ) {
        GlyphOut out;
        uint col = iid / u.maxSteps;
        uint stepIdx = iid - col * u.maxSteps;

        float4 colInfo = columns[col];
        float colX = colInfo.x;
        float head = colInfo.y;
        float tailLength = colInfo.z;
        float rowCount = colInfo.w;

        int iRowCount = max(1, int(rowCount));
        int iHeadRow = int(floor(head));
        if (iHeadRow >= iRowCount) iHeadRow -= iRowCount;
        int iRow = iHeadRow - int(stepIdx);
        if (iRow < 0) iRow += iRowCount;
        if (iRow < 0 || iRow >= iRowCount) {
            out.position = float4(2.0, 2.0, 0.0, 1.0);
            out.uv = float2(0.0);
            out.color = float4(0.0);
            return out;
        }

        float distance = head - float(iRow);
        if (distance < 0.0) distance += rowCount;

        if (distance > tailLength || (u.passMode == 1u && distance >= u.brightTailLength)) {
            out.position = float4(2.0, 2.0, 0.0, 1.0);
            out.uv = float2(0.0);
            out.color = float4(0.0);
            return out;
        }

        float yTop = floor(float(iRow) * u.rowStep - u.rowStep * 2.0 + 0.5);
        if (yTop < -u.rowStep || yTop > u.resolution.y + u.rowStep) {
            out.position = float4(2.0, 2.0, 0.0, 1.0);
            out.uv = float2(0.0);
            out.color = float4(0.0);
            return out;
        }

        uchar packed = grid[uint(iRow) * u.colCount + col];
        uint glyphIdx = uint(packed & 127u);
        bool useAccent = (packed & 128u) != 0u;

        float lutU = clamp(distance * u.invBrightTail, 0.0, 1.0);
        float3 curve = curveLut.sample(linearSampler, float2(lutU, 0.5), level(0)).rgb;
        float brightnessCurve = curve.r;
        float colorBlend = curve.g;
        float normHaloBase = curve.b;

        float3 frontRgb = useAccent ? u.accentColor.rgb : u.headColor.rgb;
        float3 baseRgb = mix(u.trailColor.rgb, frontRgb, colorBlend);
        float3 glyphRgb = useAccent ? mix(baseRgb, u.accentColor.rgb, 0.32) : baseRgb;

        float alpha;
        if (u.passMode == 0u) {
            alpha = clamp(brightnessCurve * u.exposure * (useAccent ? 1.08 : 1.0), 0.0, 1.0);
        } else {
            float headFactor = distance < 1.0 ? 1.0 : 0.72;
            alpha = normHaloBase * (useAccent ? 1.18 : 1.0) * headFactor * 0.65;
            if (alpha <= 0.002) {
                out.position = float4(2.0, 2.0, 0.0, 1.0);
                out.uv = float2(0.0);
                out.color = float4(0.0);
                return out;
            }
        }

        uint gx = glyphIdx % u.atlasCols;
        uint gy = glyphIdx / u.atlasCols;
        float2 corner = float2(float(vid & 1u), float((vid >> 1u) & 1u));
        float2 px = float2(floor(colX + 0.5) - floor(u.cellSize.x * 0.5), yTop - u.padTop) + corner * u.cellSize;
        float2 ndc = float2((px.x / u.resolution.x) * 2.0 - 1.0, 1.0 - (px.y / u.resolution.y) * 2.0);

        out.position = float4(ndc, 0.0, 1.0);
        out.uv = (float2(float(gx), float(gy)) + corner) * u.cellSize / u.atlasTexSize;
        out.color = float4(glyphRgb, alpha);
        return out;
    }

    fragment float4 glyphFragment(
        GlyphOut in [[stage_in]],
        texture2d<float> atlasTex [[texture(0)]],
        sampler linearSampler [[sampler(0)]]
    ) {
        float a = atlasTex.sample(linearSampler, in.uv).r;
        return float4(in.color.rgb, in.color.a * a);
    }

    vertex FullscreenOut fullscreenVertex(uint vid [[vertex_id]]) {
        float2 pos = float2(vid == 1u ? 3.0 : -1.0, vid == 2u ? 3.0 : -1.0);
        FullscreenOut out;
        out.position = float4(pos, 0.0, 1.0);
        out.uv = float2(pos.x * 0.5 + 0.5, 0.5 - pos.y * 0.5);
        return out;
    }

    fragment float4 blurFragment(
        FullscreenOut in [[stage_in]],
        constant BlurUniforms &u [[buffer(0)]],
        texture2d<float> srcTex [[texture(0)]],
        sampler linearSampler [[sampler(0)]]
    ) {
        float3 sum = srcTex.sample(linearSampler, in.uv).rgb * 0.2270270270;
        float2 d1 = u.dir * 1.3846153846;
        float2 d2 = u.dir * 3.2307692308;
        sum += (srcTex.sample(linearSampler, in.uv + d1).rgb + srcTex.sample(linearSampler, in.uv - d1).rgb) * 0.3162162162;
        sum += (srcTex.sample(linearSampler, in.uv + d2).rgb + srcTex.sample(linearSampler, in.uv - d2).rgb) * 0.0702702703;
        return float4(sum, 1.0);
    }

    fragment float4 bloomMergeFragment(
        FullscreenOut in [[stage_in]],
        constant BlurUniforms &u [[buffer(0)]],
        texture2d<float> srcTex [[texture(0)]],
        sampler linearSampler [[sampler(0)]]
    ) {
        return float4(srcTex.sample(linearSampler, in.uv).rgb * u.weight, 1.0);
    }

    fragment float4 bgCompositeFragment(
        FullscreenOut in [[stage_in]],
        constant BgCompositeUniforms &u [[buffer(0)]],
        texture2d<float> bloomTex [[texture(0)]],
        sampler linearSampler [[sampler(0)]]
    ) {
        float3 col = u.bgColor.rgb;
        if (u.bloomGain > 0.0001) {
            col += bloomTex.sample(linearSampler, in.uv).rgb * u.bloomGain;
        }
        float yShifted = in.position.y - u.scanOffset;
        float scanMod = yShifted - u.scanGap * floor(yShifted / u.scanGap);
        col += u.scanColor.rgb * step(scanMod, 1.0);
        return float4(col, 1.0);
    }
    """
}

// MARK: - Native CAMetalLayer Wallpaper Renderer View (Zero WebKit, Minimal VRAM)

@MainActor
final class NativeMetalRendererView: NSView {
    private let metalContext: GlyphRainMetalContext?
    private let metalLayer: CAMetalLayer?

    // Settings & Theme Cache
    private var settings: WallpaperSettings
    private var bgColor = SIMD4<Float>(3.0 / 255.0, 1.0 / 255.0, 8.0 / 255.0, 1.0)
    private var trailColor = SIMD4<Float>(75.0 / 255.0, 27.0 / 255.0, 132.0 / 255.0, 1.0)
    private var headColor = SIMD4<Float>(157.0 / 255.0, 1.0, 47.0 / 255.0, 1.0)
    private var accentColor = SIMD4<Float>(1.0, 122.0 / 255.0, 24.0 / 255.0, 1.0)

    // Viewport & Grid Geometry
    private var pixelWidth: Int = 0
    private var pixelHeight: Int = 0
    private var currentDpr: Double = 1.0
    private var fontSize: Int = 24
    private var rowStep: Int = 30
    private var referenceRowStep: Int = 25
    private var columnStep: Double = 72.0
    private var colCount: Int = 0
    private var rowCount: Int = 0
    private var maxTailLength: Int = 0

    // Compact Double-Buffered Simulation Storage (Matches maximumDrawableCount = 2)
    private var columnBuffers: [MTLBuffer] = []
    private var colBufferIndex: Int = 0
    private var colData: [SIMD4<Float>] = []
    private var gridBuffer: MTLBuffer?
    private var colLastHead: [Int32] = []
    private var colVelocity: [Double] = []

    // Shared Weak-Cached GPU Textures (Auto-Freed When Unused)
    private var atlas: GlyphAtlasResource?
    private var curveLut: CurveLutResource?

    // On-Demand Private Bloom Textures (Released Immediately When Suspended or Glow Off)
    private var fboQ1: MTLTexture?
    private var fboQ2: MTLTexture?
    private var fboE1: MTLTexture?
    private var fboE2: MTLTexture?

    // Frame Pacing & Lifecycle
    private var displayLinkStorage: AnyObject?
    private var fallbackTimer: Timer?
    private var isSuspended = false
    private var isShutDown = false
    private var maxFps: Int = 60
    private var lastFrameTime: CFTimeInterval = CACurrentMediaTime()
    private var hasPainted = false

    init(settings: WallpaperSettings) {
        self.settings = settings
        self.metalContext = GlyphRainMetalContext.shared
        self.metalLayer = metalContext != nil ? CAMetalLayer() : nil

        super.init(frame: .zero)

        if let context = metalContext, let mLayer = metalLayer {
            mLayer.device = context.device
            mLayer.pixelFormat = .bgra8Unorm
            mLayer.framebufferOnly = true
            mLayer.maximumDrawableCount = 2 // Double-buffered: saves ~20-33 MB VRAM per Retina display
            mLayer.isOpaque = true
            mLayer.displaySyncEnabled = true
            mLayer.allowsNextDrawableTimeout = true
            mLayer.backgroundColor = NSColor.black.cgColor
        }

        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.backgroundColor = NSColor.black.cgColor

        cacheThemeColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { true }

    override func makeBackingLayer() -> CALayer {
        metalLayer ?? super.makeBackingLayer()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard !isShutDown else { return }
        if window != nil {
            updateDrawableSizeAndGrid(forceRebuild: false)
            if shouldAnimate {
                startLoop()
            } else if !isSuspended {
                renderSingleFrame(advance: !hasPainted, delta: 1.0 / 60.0)
            }
        } else {
            stopLoop()
            releaseTransientTextures()
        }
    }

    override func layout() {
        super.layout()
        guard !isShutDown else { return }
        metalLayer?.frame = bounds
        if updateDrawableSizeAndGrid(forceRebuild: false), !shouldAnimate, !isSuspended {
            renderSingleFrame(advance: false, delta: 0)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard !isShutDown else { return }
        if updateDrawableSizeAndGrid(forceRebuild: false), !shouldAnimate, !isSuspended {
            renderSingleFrame(advance: false, delta: 0)
        }
    }

    func apply(settings next: WallpaperSettings) {
        guard !isShutDown else { return }
        let oldDensity = settings.density
        let oldTextScale = settings.textScale
        let oldPayload = settings.activeThemePayload
        let oldGlow = settings.glow
        let oldGlowLength = settings.glowLength
        let oldBrightness = settings.brightness
        let oldPaused = settings.isPaused
        let oldSpeed = settings.speed

        let newPayload = next.activeThemePayload
        let visualChanged =
            abs(oldDensity - next.density) > 0.001 ||
            abs(oldTextScale - next.textScale) > 0.001 ||
            abs(oldGlow - next.glow) > 0.001 ||
            abs(oldGlowLength - next.glowLength) > 0.001 ||
            abs(oldBrightness - next.brightness) > 0.001 ||
            abs(oldSpeed - next.speed) > 0.001 ||
            oldPaused != next.isPaused ||
            oldPayload != newPayload

        guard visualChanged || !hasPainted else { return }

        let densityOrScaleChanged =
            abs(oldDensity - next.density) > 0.001 ||
            abs(oldTextScale - next.textScale) > 0.001
        let wasAnimating = shouldAnimate

        settings = next
        cacheThemeColors()

        if densityOrScaleChanged {
            updateDrawableSizeAndGrid(forceRebuild: true)
        }

        if shouldAnimate {
            if !wasAnimating {
                lastFrameTime = CACurrentMediaTime()
            }
            startLoop()
        } else {
            stopLoop()
            if !isSuspended {
                renderSingleFrame(advance: !hasPainted, delta: 1.0 / 60.0)
            }
            // Free intermediate bloom textures whenever frozen/paused to minimize idle VRAM
            releaseTransientTextures()
        }
    }

    func setSuspended(_ suspended: Bool) {
        guard !isShutDown, isSuspended != suspended else { return }
        isSuspended = suspended
        if shouldAnimate {
            lastFrameTime = CACurrentMediaTime()
            startLoop()
        } else {
            stopLoop()
            releaseTransientTextures()
        }
    }

    func setMaxFps(_ fps: Int) {
        let clamped = max(15, min(60, fps))
        guard !isShutDown, maxFps != clamped else { return }
        maxFps = clamped
        if shouldAnimate {
            restartLoopWithCurrentFps()
        }
    }

    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        stopLoop()
        releaseTransientTextures()
        atlas = nil
        curveLut = nil
        columnBuffers.removeAll(keepingCapacity: false)
        colData.removeAll(keepingCapacity: false)
        gridBuffer = nil
        colLastHead.removeAll(keepingCapacity: false)
        colVelocity.removeAll(keepingCapacity: false)
    }

    // MARK: - Frame Loop (CADisplayLink on macOS 14+, Coalesced Timer on macOS 13)

    private var shouldAnimate: Bool {
        !isShutDown && !isSuspended && !settings.isPaused && window != nil
    }

    private func startLoop() {
        guard shouldAnimate else { return }
        if displayLinkStorage != nil || fallbackTimer != nil { return }

        if #available(macOS 14.0, *) {
            let link = displayLink(target: self, selector: #selector(tickFrame))
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: 24,
                maximum: Float(maxFps),
                preferred: Float(maxFps)
            )
            link.add(to: .main, forMode: .common)
            displayLinkStorage = link
        } else {
            let timer = Timer(
                timeInterval: 1.0 / Double(maxFps),
                target: self,
                selector: #selector(tickFrame),
                userInfo: nil,
                repeats: true
            )
            timer.tolerance = 0.002
            RunLoop.main.add(timer, forMode: .common)
            fallbackTimer = timer
        }
    }

    private func restartLoopWithCurrentFps() {
        if #available(macOS 14.0, *), let link = displayLinkStorage as? CADisplayLink {
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: 24,
                maximum: Float(maxFps),
                preferred: Float(maxFps)
            )
            return
        }
        stopLoop()
        startLoop()
    }

    private func stopLoop() {
        if #available(macOS 14.0, *), let link = displayLinkStorage as? CADisplayLink {
            link.invalidate()
        }
        displayLinkStorage = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
    }

    @objc private func tickFrame() {
        guard shouldAnimate else {
            stopLoop()
            return
        }
        let now = CACurrentMediaTime()
        let delta = min(0.05, max(0.001, now - lastFrameTime))
        lastFrameTime = now
        renderSingleFrame(advance: true, delta: delta)
    }

    // MARK: - Theme & Layout State

    private func cacheThemeColors() {
        let theme = settings.activeThemePayload
        bgColor = GlyphRainConstants.parseHexRGB(theme["background"])
        trailColor = GlyphRainConstants.parseHexRGB(theme["trail"])
        headColor = GlyphRainConstants.parseHexRGB(theme["head"])
        accentColor = GlyphRainConstants.parseHexRGB(theme["accent"])

        let cgBg = CGColor(
            red: CGFloat(bgColor.x),
            green: CGFloat(bgColor.y),
            blue: CGFloat(bgColor.z),
            alpha: 1.0
        )
        layer?.backgroundColor = cgBg
    }

    @discardableResult
    private func updateDrawableSizeAndGrid(forceRebuild: Bool) -> Bool {
        let logicalWidth = bounds.width
        let logicalHeight = bounds.height
        guard logicalWidth > 1, logicalHeight > 1 else { return false }

        let backingScale = Double(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        let dprLimit = (settings.density > 2.6 || settings.textScale < 0.75) ? 1.6 : 2.0
        let dpr = max(1.0, min(backingScale, dprLimit))
        let nextWidth = max(1, Int(floor(Double(logicalWidth) * dpr)))
        let nextHeight = max(1, Int(floor(Double(logicalHeight) * dpr)))

        if !forceRebuild && nextWidth == pixelWidth && nextHeight == pixelHeight && abs(dpr - currentDpr) < 0.001 {
            return false
        }

        pixelWidth = nextWidth
        pixelHeight = nextHeight
        currentDpr = dpr

        if let mLayer = metalLayer {
            mLayer.contentsScale = CGFloat(dpr)
            mLayer.drawableSize = CGSize(width: nextWidth, height: nextHeight)
        }

        fontSize = max(13, Int(round(17.0 * dpr * settings.textScale)))
        rowStep = Int(round(Double(fontSize) * 1.28))
        referenceRowStep = Int(round(17.0 * dpr * 1.1444444444 * 1.28))

        rebuildColumns()

        if let context = metalContext {
            atlas = context.atlas(for: fontSize)
        }
        // Release old-size bloom FBOs; they are lazily recreated at the new size on next draw
        releaseTransientTextures()
        hasPainted = false
        return true
    }

    private func rebuildColumns() {
        let prevColCount = colCount
        let prevRowCount = rowCount
        let prevColData = colData
        let prevGridBuf = gridBuffer

        columnStep = max(
            Double(fontSize) * 1.28,
            Double(fontSize) * (4.65 - min(settings.density, 3.2) * 1.06)
        )
        let nextColCount = Int(ceil(Double(pixelWidth) / columnStep)) + 2
        let nextRowCount = Int(ceil(Double(pixelHeight) / Double(rowStep))) + 4

        guard let device = metalContext?.device else { return }

        let colByteLen = max(16, nextColCount * MemoryLayout<SIMD4<Float>>.stride)
        let gridByteLen = max(16, nextColCount * nextRowCount)
        guard let colBuf0 = device.makeBuffer(length: colByteLen, options: .storageModeShared),
              let colBuf1 = device.makeBuffer(length: colByteLen, options: .storageModeShared),
              let nextGridBuf = device.makeBuffer(length: gridByteLen, options: .storageModeShared)
        else {
            return
        }

        let dstGrid = nextGridBuf.contents().bindMemory(to: UInt8.self, capacity: nextColCount * nextRowCount)
        let srcGrid = prevGridBuf?.contents().bindMemory(to: UInt8.self, capacity: max(1, prevColCount * prevRowCount))

        var nextColData = [SIMD4<Float>](repeating: .zero, count: nextColCount)
        var nextLastHead = [Int32](repeating: 0, count: nextColCount)
        var nextVelocity = [Double](repeating: 0, count: nextColCount)
        var nextMaxTail = 0

        for c in 0..<nextColCount {
            let laneJitter = (GlyphRainConstants.stableNoise(c, salt: 1) - 0.5) * columnStep * 0.08
            let tailLen = min(
                nextRowCount - 1,
                28 + Int(floor(GlyphRainConstants.stableNoise(c, salt: 2) * max(18.0, Double(nextRowCount) * 0.58)))
            )
            if tailLen > nextMaxTail { nextMaxTail = tailLen }

            let head: Double
            if c < prevColCount, prevRowCount > 0 {
                let prevHead = Double(prevColData[c].y)
                head = ((prevHead / Double(prevRowCount)) * Double(nextRowCount)).truncatingRemainder(dividingBy: Double(nextRowCount))
            } else {
                head = (GlyphRainConstants.stableNoise(c, salt: 3) * Double(nextRowCount)).truncatingRemainder(dividingBy: Double(nextRowCount))
            }

            let xPos = Double(c) * columnStep + columnStep * 0.5 + laneJitter
            nextColData[c] = SIMD4<Float>(Float(xPos), Float(head), Float(tailLen), Float(nextRowCount))
            nextLastHead[c] = Int32(Int(floor(head)) % nextRowCount)
            nextVelocity[c] = 15.0 + GlyphRainConstants.stableNoise(c, salt: 4) * 14.0

            for r in 0..<nextRowCount {
                if let srcGrid, c < prevColCount, r < prevRowCount {
                    dstGrid[r * nextColCount + c] = srcGrid[r * prevColCount + c]
                } else {
                    let accentBit: UInt8 = GlyphRainConstants.stableNoise(c * 4096 + r, salt: 9) > 0.945 ? 128 : 0
                    dstGrid[r * nextColCount + c] = accentBit | GlyphRainConstants.randomGlyphIndex()
                }
            }
        }

        colCount = nextColCount
        rowCount = nextRowCount
        maxTailLength = nextMaxTail
        colData = nextColData
        columnBuffers = [colBuf0, colBuf1]
        colBufferIndex = 0
        gridBuffer = nextGridBuf
        colLastHead = nextLastHead
        colVelocity = nextVelocity
    }

    private func advanceAllColumns(delta: Double) {
        guard colCount > 0, rowCount > 0, let gridBuf = gridBuffer else { return }

        let grid = gridBuf.contents().bindMemory(to: UInt8.self, capacity: colCount * rowCount)
        let speedFactor = (Double(referenceRowStep) / Double(rowStep)) * settings.speed * delta
        let rowsDouble = Double(rowCount)

        for c in 0..<colCount {
            let prevHeadRow = Int(colLastHead[c])
            var nextHead = Double(colData[c].y) + colVelocity[c] * speedFactor
            if nextHead >= rowsDouble {
                nextHead = nextHead.truncatingRemainder(dividingBy: rowsDouble)
            }
            colData[c].y = Float(nextHead)

            let currentHeadRow = Int(floor(nextHead)) % rowCount
            if currentHeadRow != prevHeadRow {
                var crossed = currentHeadRow - prevHeadRow
                if crossed < 0 { crossed += rowCount }
                if crossed > rowCount { crossed = rowCount }

                let tailLen = Int(colData[c].z)
                for step in 1...crossed {
                    let crossedHeadRow = (prevHeadRow + step) % rowCount
                    let refreshRow = ((crossedHeadRow - tailLen - 1) % rowCount + rowCount) % rowCount
                    let accentBit: UInt8 = Double.random(in: 0..<1) < 0.055 ? 128 : 0
                    grid[refreshRow * colCount + c] = accentBit | GlyphRainConstants.randomGlyphIndex()
                }
                colLastHead[c] = Int32(currentHeadRow)
            }
        }
    }

    // MARK: - On-Demand Private Bloom Textures (Zero CPU Mirror)

    private func makePrivateTexture(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private // GPU-only memory, zero system RAM copy
        return device.makeTexture(descriptor: desc)
    }

    private func ensureQuarterBloomTextures(device: MTLDevice) -> Bool {
        let qw = max(64, pixelWidth >> 2)
        let qh = max(64, pixelHeight >> 2)
        if let q1 = fboQ1, q1.width == qw, q1.height == qh, fboQ2 != nil {
            return true
        }
        fboQ1 = makePrivateTexture(device: device, width: qw, height: qh)
        fboQ2 = makePrivateTexture(device: device, width: qw, height: qh)
        return fboQ1 != nil && fboQ2 != nil
    }

    private func ensureEighthBloomTextures(device: MTLDevice) -> Bool {
        let ew = max(32, pixelWidth >> 3)
        let eh = max(32, pixelHeight >> 3)
        if let e1 = fboE1, e1.width == ew, e1.height == eh, fboE2 != nil {
            return true
        }
        fboE1 = makePrivateTexture(device: device, width: ew, height: eh)
        fboE2 = makePrivateTexture(device: device, width: ew, height: eh)
        return fboE1 != nil && fboE2 != nil
    }

    private func releaseEighthBloomTextures() {
        fboE1 = nil
        fboE2 = nil
    }

    private func releaseTransientTextures() {
        fboQ1 = nil
        fboQ2 = nil
        fboE1 = nil
        fboE2 = nil
    }

    // MARK: - Metal Frame Render

    private func renderSingleFrame(advance: Bool, delta: Double) {
        autoreleasepool {
            guard let context = metalContext,
                  let mLayer = metalLayer,
                  pixelWidth > 0,
                  pixelHeight > 0,
                  colCount > 0,
                  columnBuffers.count == 2,
                  let gridBuf = gridBuffer
            else {
                return
            }

            if atlas == nil || atlas?.fontSize != fontSize {
                atlas = context.atlas(for: fontSize)
            }
            let brightTailLength = Int(round(min(30.0, max(12.0, settings.glowLength))))
            if curveLut == nil || curveLut?.brightTailLength != brightTailLength {
                curveLut = context.curveLut(for: brightTailLength)
            }
            guard let atlas, let curveLut else { return }

            if advance {
                advanceAllColumns(delta: delta)
            }

            // Copy updated column state (~0.5-2 KB) into alternating ring buffer slot to prevent CPU/GPU hazards
            colBufferIndex = (colBufferIndex + 1) & 1
            let colBuf = columnBuffers[colBufferIndex]
            let colByteCount = colCount * MemoryLayout<SIMD4<Float>>.stride
            colData.withUnsafeBytes { raw in
                if let src = raw.baseAddress {
                    colBuf.contents().copyMemory(from: src, byteCount: colByteCount)
                }
            }

            guard let drawable = mLayer.nextDrawable(),
                  let cmdBuf = context.commandQueue.makeCommandBuffer()
            else {
                return
            }

            let glowPower = max(0.0, min(1.0, (settings.glow - 0.1) / 2.25))
            let glowLevel = Int(round(glowPower * 9.0)) + 1
            let haloBlurPx = GlyphRainConstants.haloBlurByLevel[glowLevel - 1] * Float(currentDpr)
            let haloBaseAlpha = GlyphRainConstants.haloAlphaByLevel[glowLevel - 1]
            let exposure = Float(pow(settings.brightness, 1.18))
            let hasBloom = haloBaseAlpha > 0.0001 && haloBlurPx > 0.1 && exposure > 0.001

            var glyphUniforms = GlyphUniforms(
                resolution: SIMD2<Float>(Float(pixelWidth), Float(pixelHeight)),
                cellSize: SIMD2<Float>(Float(atlas.cellW), Float(atlas.cellH)),
                atlasTexSize: SIMD2<Float>(Float(atlas.atlasW), Float(atlas.atlasH)),
                rowStep: Float(rowStep),
                padTop: Float(atlas.padTop),
                trailColor: trailColor,
                headColor: headColor,
                accentColor: accentColor,
                invBrightTail: 1.0 / Float(brightTailLength),
                brightTailLength: Float(brightTailLength),
                exposure: exposure,
                colCount: UInt32(colCount),
                maxSteps: UInt32(maxTailLength + 1),
                passMode: 0,
                atlasCols: UInt32(atlas.atlasCols)
            )

            // PASS 1: Optional 1/4-res (& 1/8-res) Separable Gaussian Bloom
            var bloomGain: Float = 0.0
            if hasBloom && ensureQuarterBloomTextures(device: context.device),
               let q1 = fboQ1, let q2 = fboQ2
            {
                let glowSteps = min(maxTailLength + 1, brightTailLength + 1)
                let glowInstances = colCount * glowSteps
                if glowInstances > 0 {
                    glyphUniforms.maxSteps = UInt32(glowSteps)
                    glyphUniforms.passMode = 1

                    let emitPass = MTLRenderPassDescriptor()
                    emitPass.colorAttachments[0].texture = q1
                    emitPass.colorAttachments[0].loadAction = .clear
                    emitPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                    emitPass.colorAttachments[0].storeAction = .store

                    if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: emitPass) {
                        enc.setRenderPipelineState(context.glyphGlowPipeline)
                        enc.setVertexBytes(&glyphUniforms, length: MemoryLayout<GlyphUniforms>.stride, index: 0)
                        enc.setVertexBuffer(colBuf, offset: 0, index: 1)
                        enc.setVertexBuffer(gridBuf, offset: 0, index: 2)
                        enc.setVertexTexture(curveLut.texture, index: 0)
                        enc.setVertexSamplerState(context.linearSampler, index: 0)
                        enc.setFragmentTexture(atlas.texture, index: 0)
                        enc.setFragmentSamplerState(context.linearSampler, index: 0)
                        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: glowInstances)
                        enc.endEncoding()
                    }

                    let qStep = max(0.5, min(2.4, haloBlurPx / 10.0))
                    encodeBlur(cmdBuf: cmdBuf, context: context, src: q1, dst: q2, dir: SIMD2<Float>(qStep / Float(q1.width), 0))
                    encodeBlur(cmdBuf: cmdBuf, context: context, src: q2, dst: q1, dir: SIMD2<Float>(0, qStep / Float(q1.height)))

                    if haloBlurPx > 18.0 && ensureEighthBloomTextures(device: context.device),
                       let e1 = fboE1, let e2 = fboE2
                    {
                        let eStep = max(0.9, min(3.2, haloBlurPx / 22.0))
                        encodeBlur(cmdBuf: cmdBuf, context: context, src: q1, dst: e2, dir: SIMD2<Float>(eStep / Float(e1.width), 0))
                        encodeBlur(cmdBuf: cmdBuf, context: context, src: e2, dst: e1, dir: SIMD2<Float>(0, eStep / Float(e1.height)))
                        if haloBlurPx > 46.0 {
                            let eStep2 = eStep * 1.35
                            encodeBlur(cmdBuf: cmdBuf, context: context, src: e1, dst: e2, dir: SIMD2<Float>(eStep2 / Float(e1.width), 0))
                            encodeBlur(cmdBuf: cmdBuf, context: context, src: e2, dst: e1, dir: SIMD2<Float>(0, eStep2 / Float(e1.height)))
                        }
                        encodeBloomMerge(cmdBuf: cmdBuf, context: context, src: e1, dst: q1, weight: 1.35)
                        bloomGain = haloBaseAlpha * exposure * 0.65
                    } else {
                        releaseEighthBloomTextures()
                        bloomGain = haloBaseAlpha * exposure * 1.15
                    }
                }
            } else if !hasBloom {
                releaseTransientTextures()
            }

            // PASS 2 + 3 COMBINED IN A SINGLE RENDER PASS ON MAIN DRAWABLE (Zero Extra TBDR Tile Store/Load!)
            let mainPass = MTLRenderPassDescriptor()
            mainPass.colorAttachments[0].texture = drawable.texture
            mainPass.colorAttachments[0].loadAction = .dontCare // Fullscreen opaque bg triangle overwrites every pixel!
            mainPass.colorAttachments[0].storeAction = .store

            if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: mainPass) {
                // Sub-pass A: Single opaque fullscreen triangle for Background + Bloom + Scanlines
                let scanGap = Float(max(4, Int(floor(5.0 * currentDpr))))
                let nowMs = CACurrentMediaTime() * 1000.0
                let scanOffset = Float(floor((nowMs * 0.018).truncatingRemainder(dividingBy: Double(scanGap))))
                let scanAlpha = Float(max(0.0, min(1.0, 0.01 * settings.brightness)))

                var bgUniforms = BgCompositeUniforms(
                    bgColor: bgColor,
                    scanColor: SIMD4<Float>(
                        headColor.x * scanAlpha,
                        headColor.y * scanAlpha,
                        headColor.z * scanAlpha,
                        1.0
                    ),
                    bloomGain: bloomGain,
                    scanGap: scanGap,
                    scanOffset: scanOffset
                )

                enc.setRenderPipelineState(context.bgCompositePipeline)
                enc.setFragmentBytes(&bgUniforms, length: MemoryLayout<BgCompositeUniforms>.stride, index: 0)
                // Always bind a valid texture even when bloomGain == 0
                enc.setFragmentTexture(fboQ1 ?? atlas.texture, index: 0)
                enc.setFragmentSamplerState(context.linearSampler, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

                // Sub-pass B: Single instanced draw call for all sharp glyphs in the SAME tile pass!
                let sharpSteps = maxTailLength + 1
                let sharpInstances = colCount * sharpSteps
                if sharpInstances > 0 {
                    glyphUniforms.maxSteps = UInt32(sharpSteps)
                    glyphUniforms.passMode = 0
                    enc.setRenderPipelineState(context.glyphSharpPipeline)
                    enc.setVertexBytes(&glyphUniforms, length: MemoryLayout<GlyphUniforms>.stride, index: 0)
                    enc.setVertexBuffer(colBuf, offset: 0, index: 1)
                    enc.setVertexBuffer(gridBuf, offset: 0, index: 2)
                    enc.setVertexTexture(curveLut.texture, index: 0)
                    enc.setVertexSamplerState(context.linearSampler, index: 0)
                    enc.setFragmentTexture(atlas.texture, index: 0)
                    enc.setFragmentSamplerState(context.linearSampler, index: 0)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: sharpInstances)
                }

                enc.endEncoding()
            }

            cmdBuf.present(drawable)
            cmdBuf.commit()
            hasPainted = true
        }
    }

    private func encodeBlur(
        cmdBuf: MTLCommandBuffer,
        context: GlyphRainMetalContext,
        src: MTLTexture,
        dst: MTLTexture,
        dir: SIMD2<Float>
    ) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return }
        var u = BlurUniforms(dir: dir, weight: 1.0)
        enc.setRenderPipelineState(context.blurPipeline)
        enc.setFragmentBytes(&u, length: MemoryLayout<BlurUniforms>.stride, index: 0)
        enc.setFragmentTexture(src, index: 0)
        enc.setFragmentSamplerState(context.linearSampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private func encodeBloomMerge(
        cmdBuf: MTLCommandBuffer,
        context: GlyphRainMetalContext,
        src: MTLTexture,
        dst: MTLTexture,
        weight: Float
    ) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .load
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return }
        var u = BlurUniforms(dir: .zero, weight: weight)
        enc.setRenderPipelineState(context.bloomMergePipeline)
        enc.setFragmentBytes(&u, length: MemoryLayout<BlurUniforms>.stride, index: 0)
        enc.setFragmentTexture(src, index: 0)
        enc.setFragmentSamplerState(context.linearSampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}
