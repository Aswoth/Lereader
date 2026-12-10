import Metal
import MetalKit
import UIKit
import simd

/// 爱阅记圆柱卷曲的 Metal 渲染器（class：贴图与网格缓存要在绘制时改写）。
///
/// 画法（与着色器一一对应，顺序不能乱）：
/// 1. 下一页：整页四边形，下一页贴图，卷轴附近按 `0.4+0.6*smoothstep(0.5,0.8)` 压暗。
/// 2. 阴影：整页四边形，黑色，alpha `0.6-0.6*smoothstep(0.35,0.8)`，叠在下一页上。
/// 3. 背面：48x32 网格，同一张前页贴图从背后看 + 爱阅记原文件
///    BackPageGradient.png 的真实像素（只剔前面）。
/// 4. 前页：同一网格，前页贴图按法线 z 分量着色（只剔后面）。
///
/// 深度：四遍都用 `.lessEqual` 比较、写深度。前页平坦部分与下一页同在 z=0，
/// 用 `.less` 会互相扎掉（z-fighting），`.lessEqual` 让后画的盖住先画的。
/// 绘制顺序是 下一页 → 阴影 → 背面 → 前页，前页平坦部分最后盖住下一页。
/// 网格三角形的绕向在裁剪空间是逆时针（前页 y 朝下，MVP 翻转 y 后正好反过来），
/// 所以 `frontFacingWinding` 用默认的 `.counterClockwise`。
final class MetalPageCurlRenderer {
    /// 圆柱半径：页面宽度的 10%，钳在 30~70pt。实测值：爱阅记视频里卷筒宽
    /// 约 140px / 页宽 720px，卷筒屏上宽度 ≈ 2R，所以 R ≈ 页宽 10%。
    /// 之前用的 22%（390pt 页上 85.8pt）是拍脑袋的数，卷筒过大、背面几乎
    /// 看不见，正面 n.z 压暗带（宽 πR/2）也跟着变宽，整片发黑。
    static func curlRadius(forWidth width: CGFloat) -> CGFloat {
        min(max(width * 0.10, 30), 70)
    }

    /// 圆柱状态：页面点坐标系（x∈[0,W] 左到右，y∈[0,H] 上到下，z 朝上）。
    struct Cylinder {
        var position: CGPoint
        var direction: CGVector
        var radius: CGFloat
    }

    private struct Uniforms {
        var mvp: simd_float4x4
        var cylinderPosition: SIMD2<Float>
        var cylinderDirection: SIMD2<Float>
        var radius: Float
    }

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let library: MTLLibrary
    private let underPipeline: MTLRenderPipelineState
    private let shadowPipeline: MTLRenderPipelineState
    private let frontPipeline: MTLRenderPipelineState
    private let backPipeline: MTLRenderPipelineState
    private let depthState: MTLDepthStencilState
    private let sampler: MTLSamplerState
    private let gradientTexture: MTLTexture
    private let textureLoader: MTKTextureLoader

    /// 网格：48x32 的页面矩形网格（位置是页面点坐标，纹理坐标 x/W、y/H），
    /// 下一页和阴影复用它的四个角顶点，只换索引。
    private static let gridColumns = 48
    private static let gridRows = 32

    private var mesh: (vertexBuffer: MTLBuffer, meshIndexBuffer: MTLBuffer, meshIndexCount: Int,
                       quadIndexBuffer: MTLBuffer, size: CGSize)?

    /// 贴图缓存：键 = 快照 version + 渲染尺寸（与 PageCurlContainerView 的
    /// imageCache 同一套键），只留最近 6 张。
    private var textureCache: [String: MTLTexture] = [:]
    private var textureCacheOrder: [String] = []
    private static let textureCacheLimit = 6

    init?(device: MTLDevice? = nil) {
        // MTLCreateSystemDefaultDevice() 在真机与模拟器上都不为空；这里用
        // 可失败初始化兜底，万一没 GPU 调用方直接退回无动画换页。
        guard let device = device ?? MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary() else { return nil }
        self.device = device
        self.commandQueue = queue
        self.library = library
        self.textureLoader = MTKTextureLoader(device: device)

        let vertexDescriptor = MTLVertexDescriptor()
        vertexDescriptor.attributes[0].format = .float2
        vertexDescriptor.attributes[0].offset = 0
        vertexDescriptor.attributes[0].bufferIndex = 0
        vertexDescriptor.attributes[1].format = .float2
        vertexDescriptor.attributes[1].offset = MemoryLayout<SIMD2<Float>>.size
        vertexDescriptor.attributes[1].bufferIndex = 0
        vertexDescriptor.layouts[0].stride = MemoryLayout<SIMD4<Float>>.size

        func pipeline(vertex: String, fragment: String, blending: Bool) -> MTLRenderPipelineState? {
            guard let vertexFunction = library.makeFunction(name: vertex),
                  let fragmentFunction = library.makeFunction(name: fragment) else { return nil }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertexFunction
            descriptor.fragmentFunction = fragmentFunction
            descriptor.vertexDescriptor = vertexDescriptor
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            descriptor.depthAttachmentPixelFormat = .depth32Float
            if blending {
                descriptor.colorAttachments[0].isBlendingEnabled = true
                descriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                descriptor.colorAttachments[0].sourceAlphaBlendFactor = .sourceAlpha
                descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try? device.makeRenderPipelineState(descriptor: descriptor)
        }

        guard let under = pipeline(vertex: "nextpage_vertex", fragment: "nextpage_fragment", blending: false),
              let shadow = pipeline(vertex: "nextpage_vertex", fragment: "shadow_fragment", blending: true),
              let front = pipeline(vertex: "front_vertex", fragment: "front_fragment", blending: false),
              let back = pipeline(vertex: "back_vertex", fragment: "back_fragment", blending: false) else {
            return nil
        }
        self.underPipeline = under
        self.shadowPipeline = shadow
        self.frontPipeline = front
        self.backPipeline = back

        let depthDescriptor = MTLDepthStencilDescriptor()
        depthDescriptor.depthCompareFunction = .lessEqual
        depthDescriptor.isDepthWriteEnabled = true
        guard let depthState = device.makeDepthStencilState(descriptor: depthDescriptor) else { return nil }
        self.depthState = depthState

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: samplerDescriptor) else { return nil }
        self.sampler = sampler

        // 背面渐变纹理：爱阅记原文件 BackPageGradient.png 的真实像素
        // （256x1 灰色渐变，CgBI 裸 deflate 解出），见 makeGradientTexture。
        // 背面片元：color.rgb*(1.0-alpha) + gradient.rgb，渐变占主导。
        guard let gradient = Self.makeGradientTexture(device: device) else { return nil }
        self.gradientTexture = gradient
    }

    // MARK: - 贴图

    /// 取一页的 Metal 贴图：缓存命中直接返回，否则从 UIImage 转一次并缓存。
    /// 不开 sRGB、不生成 mipmap；MTKTextureLoader 不翻转图片，v=0 是顶行。
    func texture(for snapshot: PageSnapshot, image: UIImage, size: CGSize) -> MTLTexture? {
        let key = "\(snapshot.version)|\(Int(size.width))x\(Int(size.height))"
        if let cached = textureCache[key] { return cached }
        guard let cgImage = image.cgImage else { return nil }
        let texture = try? textureLoader.newTexture(
            cgImage: cgImage,
            options: [.SRGB: false, .generateMipmaps: false])
        guard let texture else { return nil }
        textureCache[key] = texture
        textureCacheOrder.append(key)
        while textureCacheOrder.count > Self.textureCacheLimit, let oldest = textureCacheOrder.first {
            textureCacheOrder.removeFirst()
            textureCache.removeValue(forKey: oldest)
        }
        return texture
    }

    /// 预热：落定后把前后页的贴图提前转好，拖动开始时直接取，不卡第一下。
    func prewarmTexture(for snapshot: PageSnapshot, image: UIImage, size: CGSize) {
        _ = texture(for: snapshot, image: image, size: size)
    }

    // MARK: - 绘制

    /// 把一帧卷曲画到 MTKView 上。调用方（MetalCurlView）在主线程按需调，
    /// 手势/动画变化时才画一帧，不常驻刷新。
    func render(front: MTLTexture, under: MTLTexture, cylinder: Cylinder,
                size: CGSize, clearColor: MTLClearColor, into view: MTKView) {
        guard size.width > 0, size.height > 0,
              let passDescriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }
        // 附件状态必须在建 encoder 之前定好，建完再改无效。
        passDescriptor.colorAttachments[0].clearColor = clearColor
        passDescriptor.colorAttachments[0].loadAction = .clear
        passDescriptor.colorAttachments[0].storeAction = .store
        passDescriptor.depthAttachment.clearDepth = 1.0
        passDescriptor.depthAttachment.loadAction = .clear
        passDescriptor.depthAttachment.storeAction = .dontCare
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
            return
        }

        let mesh = meshBuffers(for: size)
        let radius = Float(cylinder.radius)
        var uniforms = Uniforms(
            mvp: Self.orthographicMatrix(size: size, radius: cylinder.radius),
            cylinderPosition: SIMD2<Float>(Float(cylinder.position.x), Float(cylinder.position.y)),
            cylinderDirection: SIMD2<Float>(Float(cylinder.direction.dx), Float(cylinder.direction.dy)),
            radius: radius)

        encoder.setDepthStencilState(depthState)
        encoder.setVertexBuffer(mesh.vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.setFragmentSamplerState(sampler, index: 0)

        // 1. 下一页（平铺在 z=0，卷轴附近压暗）。
        encoder.setRenderPipelineState(underPipeline)
        encoder.setCullMode(.none)
        encoder.setFragmentTexture(under, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: 6, indexType: .uint16,
                                      indexBuffer: mesh.quadIndexBuffer, indexBufferOffset: 0)

        // 2. 下一页上的阴影（黑色，卷轴附近最浓，远离渐隐）。
        encoder.setRenderPipelineState(shadowPipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: 6, indexType: .uint16,
                                      indexBuffer: mesh.quadIndexBuffer, indexBufferOffset: 0)

        // 3. 背面（只画翻过去平铺的部分 + 卷筒远侧的内面）。
        // 剔除方向是真机实测定的：网格平坦部分在 Metal 里是背面，
        // 所以背面这遍要剔 .back（留背面），前页那遍要剔 .front（留正面）。
        // 之前两遍写反了——前页画了卷筒远侧（n.z<0 压成纯黑大三角），
        // 背面画了平坦部分（渐变压灰），1.0.13 真机截图就是这个样子。
        encoder.setRenderPipelineState(backPipeline)
        encoder.setCullMode(.back)
        encoder.setFragmentTexture(front, index: 0)
        encoder.setFragmentTexture(gradientTexture, index: 1)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: mesh.meshIndexCount, indexType: .uint16,
                                      indexBuffer: mesh.meshIndexBuffer, indexBufferOffset: 0)

        // 4. 前页（只画平坦部分 + 卷筒近侧）。
        encoder.setRenderPipelineState(frontPipeline)
        encoder.setCullMode(.front)
        encoder.setFragmentTexture(front, index: 0)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: mesh.meshIndexCount, indexType: .uint16,
                                      indexBuffer: mesh.meshIndexBuffer, indexBufferOffset: 0)

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    // MARK: - 矩阵与网格

    /// 正交投影：x∈[0,W]→[-1,1]、y∈[0,H]→[1,-1]（Metal 裁剪空间 y 朝上，
    /// 页面 y 朝下所以翻转）、z∈[-10, 4R]→深度 [1,0]（z 越大离镜头越近，
    /// 翻过去平铺在 z=2R 的部分压在下一页上面）。
    static func orthographicMatrix(size: CGSize, radius: CGFloat) -> simd_float4x4 {
        let w = Float(size.width)
        let h = Float(size.height)
        let zNear: Float = -10
        let zFar: Float = 4 * Float(radius)
        let denom = zFar - zNear
        return simd_float4x4(columns: (
            SIMD4<Float>(2 / w, 0, 0, 0),
            SIMD4<Float>(0, -2 / h, 0, 0),
            SIMD4<Float>(0, 0, -1 / denom, 0),
            SIMD4<Float>(-1, 1, zFar / denom, 1)
        ))
    }

    private func meshBuffers(for size: CGSize) -> (vertexBuffer: MTLBuffer, meshIndexBuffer: MTLBuffer,
                                                   meshIndexCount: Int, quadIndexBuffer: MTLBuffer) {
        if let mesh, mesh.size == size {
            return (mesh.vertexBuffer, mesh.meshIndexBuffer, mesh.meshIndexCount, mesh.quadIndexBuffer)
        }
        let cols = Self.gridColumns
        let rows = Self.gridRows
        var vertices: [Float] = []
        vertices.reserveCapacity((cols + 1) * (rows + 1) * 4)
        for row in 0...rows {
            for col in 0...cols {
                let x = Float(size.width) * Float(col) / Float(cols)
                let y = Float(size.height) * Float(row) / Float(rows)
                vertices.append(contentsOf: [x, y, Float(col) / Float(cols), Float(row) / Float(rows)])
            }
        }
        // 三角形绕向：(col,row)、(col,row+1)、(col+1,row) 这个顺序，
        // 在 Metal 的窗口坐标里平坦部分是背面（真机实测：1.0.13 用
        // 「前页剔 .back、背面剔 .front」画出来是反的，大黑三角 +
        // 平坦页被压灰；对调之后才对）。渲染里两遍的剔除按这个实测来。
        var meshIndices: [UInt16] = []
        meshIndices.reserveCapacity(cols * rows * 6)
        for row in 0..<rows {
            for col in 0..<cols {
                let a = UInt16(row * (cols + 1) + col)
                let b = UInt16((row + 1) * (cols + 1) + col)
                let c = UInt16(row * (cols + 1) + col + 1)
                let d = UInt16((row + 1) * (cols + 1) + col + 1)
                meshIndices.append(contentsOf: [a, b, c, c, b, d])
            }
        }
        // 下一页 / 阴影用的整页四边形，复用网格四个角顶点。
        let topLeft = UInt16(0)
        let bottomLeft = UInt16(rows * (cols + 1))
        let topRight = UInt16(cols)
        let bottomRight = UInt16(rows * (cols + 1) + cols)
        let quadIndices: [UInt16] = [topLeft, bottomLeft, topRight, topRight, bottomLeft, bottomRight]

        let vertexBuffer = device.makeBuffer(bytes: vertices,
                                             length: vertices.count * MemoryLayout<Float>.size,
                                             options: .storageModeShared)!
        let meshIndexBuffer = device.makeBuffer(bytes: meshIndices,
                                                length: meshIndices.count * MemoryLayout<UInt16>.size,
                                                options: .storageModeShared)!
        let quadIndexBuffer = device.makeBuffer(bytes: quadIndices,
                                                length: quadIndices.count * MemoryLayout<UInt16>.size,
                                                options: .storageModeShared)!
        let built = (vertexBuffer: vertexBuffer, meshIndexBuffer: meshIndexBuffer,
                     meshIndexCount: meshIndices.count, quadIndexBuffer: quadIndexBuffer, size: size)
        mesh = built
        return (built.vertexBuffer, built.meshIndexBuffer, built.meshIndexCount, built.quadIndexBuffer)
    }

    private static func makeGradientTexture(device: MTLDevice) -> MTLTexture? {
        // 爱阅记原文件 BackPageGradient.png 的真实像素（256x1）：
        // 灰色渐变，不是黑色。存的是预乘后的 RGBA（着色器注释也写了
        // premultiplied alpha），采样到的就是这些值：x=0 (84,87,90,240)
        // 深灰蓝 -> x=255 (194,194,194,204) 近白灰；alpha 240 -> 204
        //（x=25 后恒定 204，即 0.80）。背面 = 贴图*(1-a) + gradient.rgb，
        // 渐变占主导（贴图只占 6-20%），所以背面是浅色纸面、镜像文字
        // 依稀可见。之前程序生成的黑底渐变（rgb 0、alpha 0->0.55）方向
        // 和量级都错，是 1.0.12 背面发黑的原因之一。
        // 来源：curl-evidence/back-gradient.md（CgBI 裸 deflate 解出，
        // chunk CRC 全过，256 像素完整表）。
        let hex =
            "54575af054575bef55585bee56585ced575a5dec585a5deb585a5ee9595c5fe8595d60e65b5d61e55c5e61e35d5f62e15e6063df5e6264de5f6165dc606265da" +
            "616366d8626467d7636568d5656769d4656869d266696bd1686a6cd0686b6cce696c6dcd6a6d6ecc6c6e70cc6e7072cc6f7273cc707275cc727476cc737677cc" +
            "757679cc76787acc77797bcc787a7ccc797b7dcc7a7c7ecc7b7d7ecc7c7e80cc7d7f81cc7e8082cc7e8082cc7f8182cc7f8283cc808283cc808284cc818284cc" +
            "818385cc828385cc828385cc828486cc828486cc828486cc828486cc828586cc838586cc838586cc838586cc838686cc848687cc848687cc848687cc858688cc" +
            "858688cc868789cc868789cc86888acc87898acc888a8acc888a8bcc898a8bcc8a8a8ccc8a8b8dcc8a8c8dcc8b8c8ecc8b8d8ecc8c8e8ecc8d8e8fcc8e8e90cc" +
            "8e8f90cc8e9091cc8f9092cc909192cc919292cc919293cc929294cc929394cc939495cc949596cc959696cc969697cc969798cc979798cc979899cc98999acc" +
            "999a9acc9a9a9bcc9a9b9bcc9b9c9ccc9c9c9dcc9d9d9ecc9e9e9ecc9e9e9fcc9f9f9fcc9fa0a0cca0a1a1cca1a2a2cca2a2a2cca2a2a2cca3a3a3cca4a4a4cc" +
            "a4a5a5cca5a5a6cca6a6a6cca6a6a6cca7a7a7cca7a7a7cca8a8a8cca9a9a9cca9a9aaccaaaaaaccaaaaaaccaaaaaaccabababccabababccacacacccacacaccc" +
            "adadadccadadadccaeaeaeccaeaeaeccaeaeaeccaeaeaeccafafafccafafafccb0b0b0ccb0b0b0ccb1b1b1ccb1b1b1ccb2b2b2ccb2b2b2ccb2b2b2ccb2b2b2cc" +
            "b3b3b3ccb3b3b3ccb4b4b4ccb4b4b4ccb5b5b4ccb5b5b5ccb6b6b5ccb6b6b6ccb6b6b6ccb6b6b6ccb6b6b6ccb7b7b7ccb7b7b7ccb8b8b8ccb8b8b8ccb9b8b8cc" +
            "b9b9b9ccb9b9b9ccbababaccbababaccbababaccbababaccbababaccbbbbbbccbbbbbbccbbbbbbccbcbcbcccbcbcbcccbdbcbcccbdbdbdccbdbdbdccbebdbdcc" +
            "bebebeccbebebeccbebebeccbebebeccbebebeccbebebeccbfbfbfccbfbfbfccbfbfbfccbfbfbfccc0c0c0ccc0c0c0ccc1c1c1ccc1c1c1ccc2c2c2ccc2c2c2cc" +
            "c2c2c2ccc2c2c2ccc2c2c2ccc3c3c3ccc3c3c3ccc3c3c3ccc3c3c3ccc3c3c3ccc3c3c3ccc3c3c3ccc3c3c3ccc4c4c4ccc4c4c4ccc4c4c4ccc4c4c4ccc4c4c4cc" +
            "c4c4c4ccc4c4c4ccc4c4c4ccc4c4c4ccc4c4c4ccc4c4c4ccc4c4c4ccc4c4c4ccc4c4c4ccc4c4c4ccc4c4c4ccc4c4c4ccc4c4c4ccc3c3c3ccc3c3c3ccc3c3c3cc" +
            "c3c3c3ccc3c3c3ccc3c3c3ccc3c3c3ccc3c3c3ccc3c3c3ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2cc" +
            "c2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2ccc2c2c2cc"
        var bytes: [UInt8] = []
        bytes.reserveCapacity(256 * 4)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        guard bytes.count == 256 * 4 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                                   width: 256, height: 1,
                                                                   mipmapped: false)
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, 256, 1), mipmapLevel: 0,
                        withBytes: bytes, bytesPerRow: 256 * 4)
        return texture
    }
}
