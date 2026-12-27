import RealityKit
import Accelerate
import ModelIO

#if os(macOS)
typealias PlatformColor = NSColor
#else
typealias PlatformColor = UIColor
#endif

public enum GLTFRKAssetOption: String {
    /// Use this option to indicate whether alpha-blended glTF materials being converted to
    /// RealityKit PBR should write to the depth buffer. This may improve rendering fidelity
    /// for some scenes, while it may have a detrimental effect on others. Defaults to true.
    case alphaBlendedMaterialsWriteDepth
}

fileprivate enum GLTFGaussianSplattingAttribute: String {
    case rotation = "KHR_gaussian_splatting:ROTATION"
    case scale = "KHR_gaussian_splatting:SCALE"
    case opacity = "KHR_gaussian_splatting:OPACITY"
    case shDegree0Coeff0 = "KHR_gaussian_splatting:SH_DEGREE_0_COEF_0"
}

// Omit support for RealityKit entirely on platforms (such as macOS 11 Big Sur)
// that don't have the required API or language features from the RealityKit 2
// era.
// We would, of course, prefer to use a check that actually corresponds to the
// minimum supported SDKs (macOS 12 Monterey, iOS 15, etc.), but we lack the
// tools necessary to do so, so we fall back on compiler version.
// https://forums.swift.org/t/do-we-need-something-like-if-available/40349/34
#if compiler(>=5.6) || (compiler(>6.3) && os(tvOS))

fileprivate func alignUp(_ value: Int, _ alignment: Int = 16) -> Int {
    return (value + alignment - 1) & ~(alignment - 1)
}

func packedStride(for accessor: GLTFAccessor) -> Int {
    var size = 0
    switch accessor.componentType {
    case .byte: fallthrough
    case .unsignedByte:
        size = 1
    case .short: fallthrough
    case .unsignedShort: fallthrough
    case .halfFloat:
        size = 2
    case .int: fallthrough
    case .unsignedInt: fallthrough
    case .float:
        size = 4
    case .int64: fallthrough
    case .unsignedInt64: fallthrough
    case .double:
        size = 8
    default:
        break
    }
    switch accessor.dimension {
    case .scalar:
        break
    case .vector2:
        size *= 2
    case .vector3:
        size *= 3
    case .vector4:
        size *= 4
    default:
        break
    }
    return size
}

func packedFloatArray(for accessor: GLTFAccessor) -> [Float]? {
    if accessor.dimension != .scalar { return nil }
    if accessor.componentType != .float {
        print("[GLTFKit2] Unsupported scalar component type for conversion to packed float array: \(accessor.componentType). Please file an issue if you see this message.")
        return nil
    }
    let data = GLTFPackedDataForAccessor(accessor)
    return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
}

struct GLTFRealityKitUVSet: Equatable {
    let source: Int
    let matrix: simd_float4x4

    init(_ params: GLTFTextureParams) {
        let transform = params.transform
        if let transform, transform.hasTexCoord {
            source = Int(transform.texCoord)
        } else {
            source = params.texCoord
        }
        matrix = transform?.matrix ?? matrix_identity_float4x4
    }
}

func packedFloat2Array(for accessor: GLTFAccessor, uvSet: GLTFRealityKitUVSet? = nil) -> [SIMD2<Float>]? {
    guard accessor.dimension == .vector2 else { return nil }
    switch accessor.componentType {
    case .float, .unsignedByte, .unsignedShort, .byte, .short:
        break
    default:
        return nil
    }
    let data = GLTFTransformPackedDataToFloat(GLTFPackedDataForAccessor(accessor), accessor)
    guard data.count == accessor.count * MemoryLayout<SIMD2<Float>>.stride else { return nil }
    let matrix = uvSet?.matrix ?? matrix_identity_float4x4
    return data.withUnsafeBytes { bytes in
        bytes.bindMemory(to: SIMD2<Float>.self).map { uv in
            // KHR_texture_transform operates in glTF's top-left coordinate system.
            let transformed = matrix * SIMD4(uv.x, uv.y, 0, 1)
            return SIMD2(transformed.x, 1 - transformed.y)
        }
    }
}

func packedFloat3Array(for accessor: GLTFAccessor) -> [SIMD3<Float>]? {
    if (accessor.dimension != .vector3 && accessor.dimension != .vector4) {
        return nil
    }
    switch accessor.componentType {
    case .float, .unsignedByte, .unsignedShort, .byte, .short:
        break
    default:
        return nil
    }
    let data = GLTFTransformPackedDataToFloat(GLTFPackedDataForAccessor(accessor), accessor)
    guard data.count == accessor.count * MemoryLayout<Float>.stride * 3 else { return nil }
    typealias PackedFloat3 = (Float, Float, Float)
    return data.withUnsafeBytes { bytes in
        bytes.bindMemory(to: PackedFloat3.self).map { SIMD3<Float>($0.0, $0.1, $0.2) }
    }
}

func packedQuatfArray(for accessor: GLTFAccessor) -> [simd_quatf]? {
    if accessor.dimension != .vector4 {
        return nil
    }
    if accessor.componentType != .float {
        print("[GLTFKit2] Unsupported quaternion component type: \(accessor.componentType). Please file an issue if you see this message.")
        return nil
    }
    guard let bufferView = accessor.bufferView else { return nil }
    guard let bufferData = bufferView.buffer.data else { return nil }
    let vertexCount = accessor.count
    let offset = bufferView.offset + accessor.offset
    let elementStride = (bufferView.stride != 0) ? bufferView.stride : packedStride(for: accessor)
    let vectors = [simd_quatf](unsafeUninitializedCapacity: vertexCount) { buffer, initializedCount in
        bufferData.withUnsafeBytes { rawPtr in
            guard let basePtr = rawPtr.baseAddress?.advanced(by: offset) else { initializedCount = 0; return }
            for v in 0..<vertexCount {
                let elementPtr = basePtr.advanced(by: elementStride * v).bindMemory(to: Float.self, capacity: 4)
                buffer[v] = simd_quaternion(elementPtr[0], elementPtr[1], elementPtr[2], elementPtr[3])
            }
            initializedCount = vertexCount
        }
    }
    return vectors
}

func packedFloat4Array(for accessor: GLTFAccessor) -> [SIMD4<Float>]? {
    if accessor.dimension != .vector4 {
        return nil
    }
    if accessor.componentType != .float {
        print("[GLTFKit2] Unsupported component type for conversion to packed float4 array: \(accessor.componentType). Please file an issue if you see this message.")
        return nil
    }

    guard let bufferView = accessor.bufferView else { return nil }
    guard let bufferData = bufferView.buffer.data else { return nil }

    let vertexCount = accessor.count
    let offset = bufferView.offset + accessor.offset
    let elementStride = (bufferView.stride != 0) ? bufferView.stride : packedStride(for: accessor)
    let vectors = [SIMD4<Float>](unsafeUninitializedCapacity: vertexCount) { buffer, initializedCount in
        bufferData.withUnsafeBytes { rawPtr in
            guard let basePtr = rawPtr.baseAddress?.advanced(by: offset) else { initializedCount = 0; return }
            for v in 0..<vertexCount {
                let elementPtr = basePtr.advanced(by: elementStride * v).bindMemory(to: Float.self, capacity: 4)
                buffer[v] = SIMD4(elementPtr[0], elementPtr[1], elementPtr[2], elementPtr[3])
            }
            initializedCount = vertexCount
        }
    }
    return vectors
}



func packedUShort4Array(for accessor: GLTFAccessor) -> [SIMD4<UInt16>]? {
    if (accessor.componentType != .unsignedByte && accessor.componentType != .unsignedShort) || (accessor.dimension != .vector4) {
        return nil
    }
    guard let bufferView = accessor.bufferView else { return nil }
    guard let bufferData = bufferView.buffer.data else { return nil }

    let vectorCount = accessor.count
    let offset = bufferView.offset + accessor.offset
    let vectors = [SIMD4<UInt16>](unsafeUninitializedCapacity: vectorCount) { destPtr, initializedCount in
        bufferData.withUnsafeBytes({ sourcePtr in
            initializedCount = 0
            guard let accessorBase = sourcePtr.baseAddress?.advanced(by: offset) else { return }
            switch accessor.componentType {
            case .unsignedByte:
                let sourceStride = (bufferView.stride == 0) ? MemoryLayout<SIMD4<UInt8>>.stride : bufferView.stride
                for i in 0..<vectorCount {
                    let components = accessorBase.advanced(by: sourceStride * i).bindMemory(to: UInt8.self, capacity: 4)
                    destPtr[i] = SIMD4<UInt16>(UInt16(components[0]), UInt16(components[1]), UInt16(components[2]), UInt16(components[3]))
                }
                initializedCount = vectorCount
            case .unsignedShort:
                let sourceStride = (bufferView.stride == 0) ? MemoryLayout<SIMD4<UInt16>>.stride : bufferView.stride
                if sourceStride == MemoryLayout<SIMD4<UInt16>>.stride {
                    // Source buffer view is packed; copy everything in one shot
                    memcpy(UnsafeMutableRawPointer(destPtr.baseAddress!), accessorBase, sourceStride * vectorCount)
                    initializedCount = vectorCount
                } else {
                    // We're not packed, so copy each vector individually
                    for i in 0..<vectorCount {
                        let components = accessorBase.advanced(by: sourceStride * i).bindMemory(to: UInt16.self, capacity: 4)
                        destPtr[i] = SIMD4<UInt16>(components[0], components[1], components[2], components[3])
                    }
                    initializedCount = vectorCount
                }
            default:
                break
            }
        })
    }
    return vectors
}

func packedFloat4x4(for accessor: GLTFAccessor) -> [simd_float4x4]? {
    if (accessor.componentType != .float) || (accessor.dimension != .matrix4) {
        return nil
    }
    guard let bufferView = accessor.bufferView else { return nil }
    guard let bufferData = bufferView.buffer.data else { return nil }

    let sourceStride = bufferView.stride == 0 ? MemoryLayout<simd_float4x4>.stride : bufferView.stride
    let offset = bufferView.offset + accessor.offset
    let matrices = [simd_float4x4].init(unsafeUninitializedCapacity: accessor.count) { destPtr, initializedCount in
        bufferData.withUnsafeBytes { sourceBase in
            guard let accessorBase = sourceBase.baseAddress?.advanced(by: offset) else { initializedCount = 0; return }
            if sourceStride == MemoryLayout<simd_float4x4>.stride {
                memcpy(&destPtr[0], accessorBase, sourceStride * accessor.count)
            } else {
                for i in 0..<accessor.count {
                    let srcMatrix = accessorBase.advanced(by: sourceStride * i)
                    memcpy(&destPtr[i], srcMatrix, MemoryLayout<simd_float4x4>.size)
                }
            }
            initializedCount = accessor.count;
        }
    }
    return matrices
}

func convertMinMipFilters(from filter: GLTFMinMipFilter) -> (MTLSamplerMinMagFilter, MTLSamplerMipFilter) {
    switch filter {
    case .linear:
        return (.linear, .notMipmapped)
    case .nearest:
        return (.nearest, .notMipmapped)
    case .nearestNearest:
        return (.nearest, .nearest)
    case .linearNearest:
        return (.linear, .nearest)
    case .nearestLinear:
        return (.nearest, .linear)
    default:
        return (.linear, .linear)
    }
}

func convertMagFilter(from filter: GLTFMagFilter) -> MTLSamplerMinMagFilter {
    switch (filter) {
    case .nearest:
        return .nearest
    default:
        return .linear
    }
}

func convertAddressMode(from addressMode: GLTFAddressMode) -> MTLSamplerAddressMode {
    switch addressMode {
    case .repeat:
        return .repeat
    case .mirroredRepeat:
        return .mirrorRepeat
    default:
        return .clampToEdge
    }
}

extension MTLSamplerDescriptor {
    convenience init(from sampler: GLTFTextureSampler) {
        self.init()
        self.normalizedCoordinates = true
        let (minFilter, mipFilter) = convertMinMipFilters(from: sampler.minMipFilter)
        self.minFilter = minFilter
        self.mipFilter = mipFilter
        self.magFilter = convertMagFilter(from: sampler.magFilter)
        self.sAddressMode = convertAddressMode(from: sampler.wrapS)
        self.tAddressMode = convertAddressMode(from: sampler.wrapT)
    }
}

fileprivate class UniqueNameGenerator {
    private var countsForPrefixes = [String : Int]()

    func nextUniqueName(prefix: String) -> String {
        if let existingCount = countsForPrefixes[prefix] {
            countsForPrefixes[prefix] = existingCount + 1
            return "\(prefix)\(existingCount + 1)"
        } else {
            countsForPrefixes[prefix] = 1
            return "\(prefix)1"
        }
    }
}

fileprivate struct PackedFloat3View {
    private let data: Data
    private let count: Int

    init(_ data: Data) {
        self.data = data
        self.count = data.count / (MemoryLayout<Float>.stride * 3)
    }

    subscript(i: Int) -> SIMD3<Float> {
        precondition(i < count)
        let base = i * MemoryLayout<Float>.stride * 3
        return data.withUnsafeBytes { bytes in
            SIMD3<Float>(bytes.load(fromByteOffset: base,     as: Float.self),
                         bytes.load(fromByteOffset: base + 4, as: Float.self),
                         bytes.load(fromByteOffset: base + 8, as: Float.self))
        }
    }
}

@available(macOS 12.0, iOS 15.0, tvOS 26.0, *)
class GLTFRealityKitResourceContext {
    static let textureCoordinateSemantics: [MeshBuffers.Semantic<SIMD2<Float>>] = {
        #if compiler(>=6.4)
        if #available(macOS 27.0, iOS 27.0, tvOS 27.0, visionOS 27.0, *) {
            return [MeshBuffers.textureCoordinates, MeshBuffers.textureCoordinates1,
                    MeshBuffers.textureCoordinates2, MeshBuffers.textureCoordinates3,
                    MeshBuffers.textureCoordinates4, MeshBuffers.textureCoordinates5,
                    MeshBuffers.textureCoordinates6, MeshBuffers.textureCoordinates7]
        }
        #endif
        return [MeshBuffers.textureCoordinates]
    }()

    enum ColorMask : Equatable {
        case red
        case green
        case blue
        case rgb, alpha
        case specular(weights: SIMD3<Float>, useAlpha: Bool)
        case mask(cutoff: Float, factor: Float)
        case all

        var textureSwizzle: MTLTextureSwizzleChannels {
            switch self {
            case .red:
                return MTLTextureSwizzleChannels(red: .red, green: .red, blue: .red, alpha: .alpha)
            case .green:
                return MTLTextureSwizzleChannels(red: .green, green: .green, blue: .green, alpha: .alpha)
            case .blue:
                return MTLTextureSwizzleChannels(red: .blue, green: .blue, blue: .blue, alpha: .alpha)
            case .rgb:
                return MTLTextureSwizzleChannels(red: .red, green: .green, blue: .blue, alpha: .one)
            case .alpha:
                return MTLTextureSwizzleChannels(red: .alpha, green: .alpha, blue: .alpha, alpha: .one)
            case .all, .mask, .specular:
                return MTLTextureSwizzleChannels(red: .red, green: .green, blue: .blue, alpha: .alpha)
            }
        }
    }

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private var cgImagesForImageIdentifiers = [UUID : CGImage]()
    private var textureResourcesForImageIdentifiers = [UUID : [(RealityKit.TextureResource, ColorMask)]]()

    var defaultMaterial: any Material {
        return RealityKit.SimpleMaterial(color: .init(white: 0.5, alpha: 1.0), isMetallic: false)
    }

    init() {
        guard let metalDevice = MTLCreateSystemDefaultDevice() else {
            fatalError("Unable to create Metal system default device")
        }
        self.device = metalDevice
        self.commandQueue = metalDevice.makeCommandQueue()!
    }

    @MainActor func texture(for gltfTextureParams: GLTFTextureParams, channels: ColorMask,
                            semantic: RealityKit.TextureResource.Semantic) -> RealityKit.PhysicallyBasedMaterial.Texture?
    {
        let gltfTexture = gltfTextureParams.texture
        guard let image = (gltfTexture.basisUSource ?? gltfTexture.webpSource ?? gltfTexture.source) else { return nil }
        if let resource = textureResource(for:image, channels: channels, semantic: semantic) {
            let descriptor = MTLSamplerDescriptor(from: gltfTexture.sampler ?? GLTFTextureSampler())
            let sampler = MaterialParameters.Texture.Sampler(descriptor)
            return RealityKit.PhysicallyBasedMaterial.Texture(resource, sampler: sampler)
        }
        return nil
    }

    @MainActor func textureResource(for gltfImage: GLTFImage, channels: ColorMask,
                                    semantic: RealityKit.TextureResource.Semantic) -> RealityKit.TextureResource?
    {
        let existingResources = textureResourcesForImageIdentifiers[gltfImage.identifier]
        if let existingMatch = existingResources?.first(where: { $0.1 == channels })?.0 {
            return existingMatch
        }

        #if compiler(>=6.0)
        if #available(macOS 15.0, iOS 18.0, visionOS 2.0, *) {
            if gltfImage.inferMediaType() == GLTFMediaTypeKTX2 {
                let mtlTexture = gltfImage.newTexture(with: device)
                guard let sourceTexture = mtlTexture else { return nil }
                do {
                    let lowLevelDesc = LowLevelTexture.Descriptor(textureType: sourceTexture.textureType,
                                                                  pixelFormat: sourceTexture.pixelFormat,
                                                                  width: sourceTexture.width,
                                                                  height: sourceTexture.height,
                                                                  depth: sourceTexture.depth,
                                                                  mipmapLevelCount: sourceTexture.mipmapLevelCount,
                                                                  arrayLength: sourceTexture.arrayLength,
                                                                  textureUsage: [.shaderRead],
                                                                  swizzle: channels.textureSwizzle)
                    let lowLevelTexture = try LowLevelTexture(descriptor: lowLevelDesc)
                    if let commandBuffer = commandQueue.makeCommandBuffer() {
                        let targetTexture = lowLevelTexture.replace(using: commandBuffer)
                        if let blitEncoder = commandBuffer.makeBlitCommandEncoder() {
                            blitEncoder.copy(from: sourceTexture, to: targetTexture)
                            blitEncoder.endEncoding()
                        }
                        commandBuffer.commit()
                    }
                    let resource = try TextureResource(from: lowLevelTexture)
                    if textureResourcesForImageIdentifiers[gltfImage.identifier] != nil {
                        textureResourcesForImageIdentifiers[gltfImage.identifier]!.append((resource, channels))
                    } else {
                        textureResourcesForImageIdentifiers[gltfImage.identifier] = [(resource, channels)]
                    }
                    return resource
                } catch {
                    print("[GLTFKit2] Error occurred when converting KTX2 texture to RealityKit TextureResource: \(error)")
                    return nil
                }
            }
        }
        #endif

        var cgImage = cgImagesForImageIdentifiers[gltfImage.identifier]
        if cgImage == nil {
            cgImage = gltfImage.newCGImage()?.takeRetainedValue()
            if cgImage != nil {
                cgImagesForImageIdentifiers[gltfImage.identifier] = cgImage
            }
        }
        guard let originalImage = cgImage,
              let resource = imageResource(originalImage, channels: channels, semantic: semantic) else { return nil }
        if textureResourcesForImageIdentifiers[gltfImage.identifier] != nil {
            textureResourcesForImageIdentifiers[gltfImage.identifier]!.append((resource, channels))
        } else {
            textureResourcesForImageIdentifiers[gltfImage.identifier] = [(resource, channels)]
        }

        return resource
    }

    @MainActor private func imageResource(_ image: CGImage, channels: ColorMask,
                                          semantic: TextureResource.Semantic) -> TextureResource? {
        let sourceImage: CGImage
        switch channels {
        case .rgb, .alpha, .mask, .specular:
            guard let component = materialImage(from: image, channels: channels) else { return nil }
            sourceImage = component
        default:
            #if os(visionOS)
            guard let image = decodeCGImage(image) else { return nil }
            #endif
            guard let component = (channels == .all) ? image :
                    singleChannelImage(from: image, channels: channels) else { return nil }
            sourceImage = component
        }
        let options = TextureResource.CreateOptions(semantic: semantic)
        #if !os(tvOS)
        return try? TextureResource.generate(from: sourceImage, options: options)
        #else
        return try? TextureResource(image: sourceImage, options: options)
        #endif
    }

    private func rgbaFormat(_ alpha: CGImageAlphaInfo) -> vImage_CGImageFormat? {
        vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32,
                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                             bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
                             renderingIntent: .defaultIntent)
    }

    private func straightRGBA(from image: CGImage) -> vImage_Buffer? {
        guard let format = rgbaFormat(.last) else { return nil }
        return try? vImage_Buffer(cgImage: image, format: format)
    }

    // Decode straight RGBA before dropping alpha. Drawing into a premultiplied
    // context first would lose RGB at alpha zero and dim surviving mask texels.
    private func materialImage(from image: CGImage, channels: ColorMask) -> CGImage? {
        let hasAlpha = ![CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        if !hasAlpha && channels == .rgb { return image }
        if !hasAlpha && channels == .alpha { return nil }
        guard var rgba = straightRGBA(from: image) else { return nil }
        defer { rgba.free() }
        if case let .mask(cutoff, factor) = channels {
            // ARView still blends surviving mask texels. Quantize coverage before
            // upload, caching each cutoff/factor separately for shared images.
            let identity = Array(UInt8.min...UInt8.max)
            let coverage = identity.map { Float($0) / 255 * factor >= cutoff ? UInt8.max : UInt8.min }
            guard vImageTableLookUp_ARGB8888(&rgba, &rgba, identity, identity, identity, coverage,
                                              vImage_Flags()) == kvImageNoError,
                  let format = rgbaFormat(.last) else { return nil }
            return try? rgba.createCGImage(format: format)
        }
        if channels == .rgb {
            guard let format = rgbaFormat(.noneSkipLast) else { return nil }
            return try? rgba.createCGImage(format: format)
        }
        guard let gray = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 8,
                                              colorSpace: CGColorSpace(name: CGColorSpace.linearGray)!,
                                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                              renderingIntent: .defaultIntent),
              var scalar = try? vImage_Buffer(width: image.width, height: image.height, bitsPerPixel: 8) else { return nil }
        defer { scalar.free() }
        if case let .specular(weights, useAlpha) = channels {
            // Decode sRGB before reducing the tinted reflection to linear luminance.
            // The optional strength channel is already linear.
            let table = (0...255).map { byte -> SIMD3<Float> in
                let x = Float(byte) / 255
                let linear = x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
                return weights * linear
            }
            for y in 0..<image.height {
                let row = rgba.data.advanced(by: y * rgba.rowBytes).assumingMemoryBound(to: SIMD4<UInt8>.self)
                let output = scalar.data.advanced(by: y * scalar.rowBytes).assumingMemoryBound(to: UInt8.self)
                for x in 0..<image.width {
                    let pixel = row[x]
                    let value = table[Int(pixel.x)].x + table[Int(pixel.y)].y + table[Int(pixel.z)].z
                    let strength = useAlpha ? Float(pixel.w) : 255
                    output[x] = UInt8(min(255, max(0, value * strength)).rounded())
                }
            }
        } else {
            guard vImageExtractChannel_ARGB8888(&rgba, &scalar, 3, vImage_Flags()) == kvImageNoError else { return nil }
        }
        return try? scalar.createCGImage(format: gray)
    }

    func singleChannelImage(from cgImage: CGImage, channels: ColorMask) -> CGImage? {
        guard (cgImage.colorSpace?.model == .rgb) else {
            // Can't extract from a non-RGB[A] image with this method. Fall back to the input image hoping it's monochrome.
            return cgImage
        }
        guard let inputFormat = vImage_CGImageFormat(cgImage: cgImage) else { return nil }
        guard var inputBuffer = try? vImage_Buffer(cgImage: cgImage, format: inputFormat) else { return nil }
        defer { inputBuffer.free() }
        var outputBuffer = vImage_Buffer()
        vImageBuffer_Init(&outputBuffer, inputBuffer.height, inputBuffer.width, inputFormat.bitsPerPixel, vImage_Flags())
        defer { outputBuffer.data.deallocate() }
        var channel = 0
        switch (channels) { case .red: channel = 0; case .green: channel = 1; case .blue: channel = 2; default: break }
        let outputColorSpace = CGColorSpace(name: CGColorSpace.linearGray)!
        let outputFormat = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 8, colorSpace: outputColorSpace,
                                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                                renderingIntent: .defaultIntent)!
        vImageExtractChannel_ARGB8888(&inputBuffer, &outputBuffer, channel, vImage_Flags())
        let outputImage = try? outputBuffer.createCGImage(format: outputFormat)
        return outputImage
    }

    func decodeCGImage(_ image: CGImage) -> CGImage? {
        let isSingleChannel = (image.colorSpace?.model == .monochrome)
        let wantsAlpha = ![CGImageAlphaInfo.none, CGImageAlphaInfo.noneSkipLast, CGImageAlphaInfo.noneSkipFirst].contains(image.alphaInfo)
        let bitsPerComponent = 8
        let width = image.width, height = image.height
        let bytesPerPixel = isSingleChannel ? 1 : 4
        let bytesPerRow = bytesPerPixel * width
        let colorSpace = CGColorSpace(name: isSingleChannel ? CGColorSpace.genericGrayGamma2_2 : CGColorSpace.sRGB)!
        var bitmapInfo: UInt32 = 0
        if (wantsAlpha) {
            if (image.alphaInfo == .alphaOnly) {
                bitmapInfo |= image.alphaInfo.rawValue
            } else {
                bitmapInfo |= CGImageAlphaInfo.premultipliedLast.rawValue
            }
        } else {
            if (isSingleChannel) {
                bitmapInfo |= CGImageAlphaInfo.none.rawValue
            } else {
                bitmapInfo |= CGImageAlphaInfo.noneSkipLast.rawValue
            }
        }
        guard let context = CGContext(data: nil,
                                      width: width,
                                      height: height,
                                      bitsPerComponent: bitsPerComponent,
                                      bytesPerRow: bytesPerRow,
                                      space: colorSpace,
                                      bitmapInfo: bitmapInfo) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height), byTiling: false)
        let image = context.makeImage()
        return image
    }
}

@available(macOS 12.0, iOS 15.0, tvOS 26.0, *)
private extension GLTFMesh {
    var blendShapeNames: [String] {
        let names = targetNames ?? []
        var used = Set<String>()
        guard let primitive = primitives.first else { return [] }
        return primitive.targets.indices.map { index in
            let proposed = index < names.count ? names[index] : ""
            var name = proposed.isEmpty ? "Target\(index)" : proposed
            while !used.insert(name).inserted {
                name += "_\(index)"
            }
            return name
        }
    }
}

@available(iOS 13.0, tvOS 26.0, *)
fileprivate extension GLTFTransformSampler {
    func transform(at time: Float) -> Transform {
        let translation = translation.value(at: time)
        let rotation = rotation.value(at: time)
        let scale = scale.value(at: time)
        return Transform(scale: scale, rotation: rotation, translation: translation)
    }
}

@available(macOS 12.0, iOS 15.0, tvOS 26.0, *)
public class GLTFRealityKitLoader {

#if os(macOS)
    let colorSpace = NSColorSpace(cgColorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!)!
#else
    let colorSpace = CGColorSpace(name: CGColorSpace.linearSRGB)!
#endif
    private let nameGenerator = UniqueNameGenerator()

    private var nodePaths = [UUID : BindTarget.EntityPath]()
    private struct SkinBinding {
        let path: BindTarget.EntityPath
        let joints: [GLTFNode]
        let rootTransforms: [UUID: simd_float4x4]
    }
    private var skinBindings = [SkinBinding]()

    private func sceneMatrix(_ node: GLTFNode?) -> simd_float4x4 {
        guard let node else { return matrix_identity_float4x4 }
        return sceneMatrix(node.parent) * node.matrix
    }

    public static func load(from url: URL) async throws -> RealityKit.Entity {
        let asset = try GLTFAsset(url: url)
        if let scene = asset.defaultScene {
            return await MainActor.run {
                return convert(scene: scene, asset: asset)
            }
        } else {
            throw NSError(domain: GLTFErrorDomain,
                          code: GLTFErrorCodeNoDefaultScene,
                          userInfo: [ NSLocalizedDescriptionKey : "The glTF asset did not specify a default scene" ])
        }
    }

    @MainActor public static func convert(scene: GLTFScene, options: [GLTFRKAssetOption : Any]? = nil) -> RealityKit.Entity {
        let instance = GLTFRealityKitLoader()
        return instance.convert(scene: scene, asset: nil, options: options ?? [:])
    }

    @MainActor public static func convert(scene: GLTFScene, asset: GLTFAsset?, options: [GLTFRKAssetOption : Any]? = nil) -> RealityKit.Entity {
        let instance = GLTFRealityKitLoader()
        return instance.convert(scene: scene, asset: asset, options: options ?? [:])
    }

    @MainActor func convert(scene: GLTFScene, asset: GLTFAsset? = nil, options: [GLTFRKAssetOption : Any]) -> RealityKit.Entity {
        let context = GLTFRealityKitResourceContext()

        if let extensions = asset?.extensionsUsed, extensions.contains("KHR_materials_pbrSpecularGlossiness") {
            print("[GLTFKit2] This asset uses a deprecated extension (KHR_materials_pbrSpecularGlossiness). Material appearance may suffer.")
        }

        let rootEntity = Entity()
        rootEntity.name = "glTF_\(scene.name ?? "Scene")_Root"

        do {
            let rootNodes = try scene.nodes.compactMap { try self.convert(node: $0, options: options, context: context) }

            for rootNode in rootNodes {
                rootEntity.addChild(rootNode)
            }
        } catch {
            fatalError("Error when converting scene: \(error)")
        }

        if #available(macOS 14.0, iOS 17.0, visionOS 2.0, *) {
            for animation in asset?.animations ?? [] {
                guard animation.channels.contains(where: {
                    $0.target.node != nil && $0.target.path != GLTFAnimationPath.visible.rawValue
                }) else { continue }
                let rkAnimation = try? convert(animation: animation)
                rkAnimation?.store(in: rootEntity)
            }
        }

        return rootEntity
    }

    @MainActor func convert(node gltfNode: GLTFNode,
                            options: [GLTFRKAssetOption : Any],
                            context: GLTFRealityKitResourceContext) throws -> RealityKit.Entity
    {
        let nodeEntity = ModelEntity()

        // TODO: This only ensures uniqueness for unnamed nodes; the asset could still contain duplicate names.
        nodeEntity.name = gltfNode.name ?? nameGenerator.nextUniqueName(prefix: "Node")

        let parentPath = gltfNode.parent.flatMap { nodePaths[$0.identifier] }
        let path = parentPath?.entity(nodeEntity.name) ?? BindTarget.entity(nodeEntity.name)
        nodePaths[gltfNode.identifier] = path
        nodeEntity.transform = Transform(matrix: gltfNode.matrix)
        // RealityKit propagates disabled ancestors while preserving each child's local state.
        nodeEntity.isEnabled = gltfNode.isVisible

        var skeleton: Any?
        #if compiler(>=6.0)
        if #available(macOS 15.0, iOS 18.0, visionOS 2.0, *) {
            if let skin = gltfNode.skin {
                var roots = [UUID: simd_float4x4]()
                if let meshSkeleton = convert(skin: skin, meshMatrix: sceneMatrix(gltfNode), rootTransforms: &roots) {
                    skeleton = meshSkeleton
                    skinBindings.append(SkinBinding(path: path, joints: skin.joints, rootTransforms: roots))
                }
            }
        }
        #endif

        if let gltfMesh = gltfNode.mesh,
           let meshComponent = try convert(mesh: gltfMesh, skeleton: skeleton, options: options, context: context) {
            nodeEntity.components.set(meshComponent)
            #if compiler(>=6.0)
            if #available(macOS 15.0, iOS 18.0, visionOS 2.0, *) {
                let names = gltfMesh.blendShapeNames
                if !names.isEmpty {
                    let mapping = BlendShapeWeightsMapping(meshResource: meshComponent.mesh)
                    var component = BlendShapeWeightsComponent(weightsMapping: mapping)
                    let weights = gltfNode.weights ?? gltfMesh.weights ?? []
                    // RealityKit may enumerate the offsets in a different order from glTF.
                    let defaults = Dictionary(uniqueKeysWithValues: zip(names, weights.map { $0.floatValue }))
                    for var data in component.weightSet {
                        data.weights = BlendShapeWeights(data.weightNames.map { defaults[$0] ?? 0 })
                        _ = component.weightSet.set(data)
                    }
                    nodeEntity.components.set(component)
                }
            }
            #endif
        }

        #if compiler(>=6.4) && (os(iOS) || os(visionOS) || os(macOS)) && !targetEnvironment(simulator)
        if #available(macOS 27.0, iOS 27.0, visionOS 27.0, *) {
            if let gltfMesh = gltfNode.mesh {
                // Gaussian splats aren't meshes, so we handle them separately, creating an
                // individual splat entity per splat primitive.
                let splatPrimitives = gltfMesh.primitives.filter { $0.gaussianSplatting != nil }
                for primitive in splatPrimitives {
                    let (splatResource, splatBounds) = try convert(splatPrimitive: primitive)
                    let splatEntity = Entity()
                    splatEntity.components.set(GaussianSplatComponent(splatResource))
                    assert(splatEntity.components.has(GaussianSplatComponent.self))
                    nodeEntity.addChild(splatEntity)
                    // These nodes are temporary; they give the splat entity a visible extent, because
                    // by default, splats are not factored into entities' visible bounds.
                    var boundingMaterial = UnlitMaterial(color: .white)
                    boundingMaterial.blending = .transparent(opacity: 0.002)
                    let boundingBox = MeshResource.generateBox(size: 0.001)
                    let minBoundingEntity = ModelEntity(mesh: boundingBox, materials: [boundingMaterial])
                    minBoundingEntity.transform.translation = splatBounds.min
                    nodeEntity.addChild(minBoundingEntity)
                    let maxBoundingEntity = ModelEntity(mesh: boundingBox, materials: [boundingMaterial])
                    maxBoundingEntity.transform.translation = splatBounds.max
                    nodeEntity.addChild(maxBoundingEntity)
                }
            }
        }
        #endif

        if #available(visionOS 2.0, *) {
            if let gltfLight = gltfNode.light {
                switch gltfLight.type {
                case .directional:
                    nodeEntity.components.set(convert(directionalLight: gltfLight))
                case .point:
                    nodeEntity.components.set(convert(pointLight: gltfLight))
                case .spot:
                    nodeEntity.components.set(convert(spotLight: gltfLight))
                default:
                    break
                }
            }
        }

        if let gltfCamera = gltfNode.camera, let cameraComponent = convert(camera: gltfCamera) {
            nodeEntity.components.set(cameraComponent)
        }

        for childNode in gltfNode.childNodes {
            nodeEntity.addChild(try convert(node: childNode, options: options, context: context))
        }

        return nodeEntity
    }

    #if compiler(>=6.0) || os(visionOS)
    @available(macOS 15.0, iOS 18.0, visionOS 2.0, *)
    func convert(skin gltfSkin: GLTFSkin, meshMatrix: simd_float4x4,
                 rootTransforms: inout [UUID: simd_float4x4]) -> MeshResource.Skeleton? {
        let skeletonName = gltfSkin.name ?? nameGenerator.nextUniqueName(prefix: "Skin")
        let jointNames = gltfSkin.joints.compactMap { return $0.name }

        let jointParents = gltfSkin.joints.map { skeletonNode in
            if let parent = skeletonNode.parent {
                return gltfSkin.joints.firstIndex(of: parent)
            } else {
                return nil
            }
        }

        // Unanimated joints use the glTF node transforms. Inverse bind matrices
        // can include mesh offsets and cannot reliably reconstruct this pose.
        let toMesh = meshMatrix.determinant == 0 ? matrix_identity_float4x4 : meshMatrix.inverse
        let restPose = zip(gltfSkin.joints, jointParents).map { node, parentIndex -> Transform in
            guard parentIndex == nil else { return Transform(matrix: node.matrix) }
            // Root joints use the same mesh space at rest and during playback.
            let root = toMesh * sceneMatrix(node.parent)
            rootTransforms[node.identifier] = root
            return Transform(matrix: root * node.matrix)
        }

        let ibmMatrices = {
            if let ibmAccessor = gltfSkin.inverseBindMatrices, let matrices = packedFloat4x4(for: ibmAccessor) {
                return matrices
            } else {
                return [simd_float4x4](repeating: matrix_identity_float4x4, count: jointNames.count)
            }
        }()

        return MeshResource.Skeleton(id: skeletonName, jointNames: jointNames,
                                     inverseBindPoseMatrices: ibmMatrices, restPoseTransforms: restPose,
                                     parentIndices: jointParents)
    }
    #endif

    @MainActor func convert(mesh gltfMesh: GLTFMesh, skeleton: Any? /*MeshResource.Skeleton?*/ = nil,
                            options: [GLTFRKAssetOption : Any],
                            context: GLTFRealityKitResourceContext) throws -> RealityKit.ModelComponent?
    {
        var skeletonID: String?
        #if compiler(>=6.0) || os(visionOS)
        if #available(macOS 15.0, iOS 18.0, *) {
            if let skeleton = skeleton as? MeshResource.Skeleton {
                skeletonID = skeleton.id
            }
        }
        #endif

        typealias PartMaterialPair = (MeshResource.Part, any RealityKit.Material)
        var primitiveMaterialIndex: Int = 0
        let blendShapeNames = gltfMesh.blendShapeNames
        let partsAndMaterials = try gltfMesh.primitives.compactMap { primitive -> PartMaterialPair? in
            if var part = self.convert(primitive: primitive, materialIndex: primitiveMaterialIndex,
                                       skeletonID: skeletonID, blendShapeNames: blendShapeNames)
            {
                var uvSets: [GLTFRealityKitUVSet] = []
                let material = try self.convert(material: primitive.material, context: context, options: options, uvSets: &uvSets)
                for (index, semantic) in GLTFRealityKitResourceContext.textureCoordinateSemantics.enumerated() {
                    let set = index < uvSets.count ? uvSets[index] : nil
                    let source = set?.source ?? index
                    if let attribute = primitive.attribute(forName: "TEXCOORD_\(source)"),
                       let coords = packedFloat2Array(for: attribute.accessor, uvSet: set) {
                        part[semantic] = MeshBuffers.TextureCoordinates(coords)
                    }
                }
                primitiveMaterialIndex += 1
                return (part, material)
            }
            // If we fail to create a part from a primitive, omit it from the list.
            return nil
        }

        if partsAndMaterials.count == 0 {
            // If we weren't able to successfully build any parts for our primitives, don't bother generating a mesh.
            return nil
        }

        let parts = partsAndMaterials.map { $0.0 }
        let materials = partsAndMaterials.map { $0.1 }
        
        // TODO: This only ensures uniqueness for unnamed meshes; the asset could still contain duplicate names.
        let modelName = gltfMesh.name ?? nameGenerator.nextUniqueName(prefix: "Mesh")
        let model = MeshResource.Model(id: modelName, parts: parts)

        var meshContents = MeshResource.Contents()
        meshContents.models = MeshModelCollection([model])
        #if compiler(>=6.0) || os(visionOS)
        if #available(macOS 15.0, iOS 18.0, *) {
            if let skeleton = skeleton as? MeshResource.Skeleton {
                meshContents.skeletons = MeshSkeletonCollection([skeleton])
            }
        }
        #endif

        let meshResource = try MeshResource.generate(from: meshContents)
        let modelComponent = ModelComponent(mesh: meshResource, materials: materials)

        return modelComponent
    }

    func convert(primitive gltfPrimitive: GLTFPrimitive, materialIndex: Int = 0, skeletonID: String? = nil,
                 blendShapeNames: [String]) -> RealityKit.MeshResource.Part?
    {
        guard let indexData = GLTFTriangleIndexDataForPrimitive(gltfPrimitive) else { return nil }

        let partName = nameGenerator.nextUniqueName(prefix: "Primitive")
        var part = MeshResource.Part(id: partName, materialIndex: materialIndex)

        if let positionAttribute = gltfPrimitive.attribute(forName: "POSITION"),
           let positionArray = packedFloat3Array(for: positionAttribute.accessor)
        {
            part[MeshBuffers.positions] = MeshBuffers.Positions(positionArray)

            #if compiler(>=6.0)
            if #available(macOS 15.0, iOS 18.0, visionOS 2.0, *) {
                // RealityKit takes position deltas. Keep a zero buffer for targets
                // that only affect normals or tangents so weight indices stay aligned.
                for (name, target) in zip(blendShapeNames, gltfPrimitive.targets) {
                    let offsets: [SIMD3<Float>]
                    if let accessor = target.first(where: { $0.name == "POSITION" })?.accessor,
                       accessor.dimension == .vector3, accessor.count == positionArray.count {
                        let data = GLTFTransformPackedDataToFloat(GLTFPackedDataForAccessor(accessor), accessor)
                        guard data.count == accessor.count * 12 else { continue }
                        let view = PackedFloat3View(data)
                        offsets = positionArray.indices.map { view[$0] }
                    } else {
                        offsets = Array(repeating: .zero, count: positionArray.count)
                    }
                    part.setBlendShapeOffsets(named: name, buffer: MeshBuffers.BlendShapeOffsets(offsets))
                }
            }
            #endif
        }

        if let normalAttribute = gltfPrimitive.attribute(forName: "NORMAL"),
           let normalArray = packedFloat3Array(for: normalAttribute.accessor)
        {
            part[MeshBuffers.normals] = MeshBuffers.Normals(normalArray)
        }

        if let tangentAttribute = gltfPrimitive.attribute(forName: "TANGENT"),
           let tangentArray = packedFloat3Array(for: tangentAttribute.accessor)
        {
            part[MeshBuffers.tangents] = MeshBuffers.Tangents(tangentArray)
        }

        #if compiler(>=6.0) || os(visionOS)
        if #available(macOS 15.0, iOS 18.0, *) {
            if let joints0Attribute = gltfPrimitive.attribute(forName: "JOINTS_0"),
               let weights0Attribute = gltfPrimitive.attribute(forName: "WEIGHTS_0"),
               let jointsArray = packedUShort4Array(for: joints0Attribute.accessor),
               let weightsArray = packedFloat4Array(for: weights0Attribute.accessor)
            {
                let weightsPerVertex = 4
                func jointInfluences(forJoints joints: [SIMD4<UInt16>], weights: [SIMD4<Float>]) -> [MeshJointInfluence] {
                    return zip(joints, weights).reduce(into: [MeshJointInfluence]()) { partialResult, jointsAndWeights in
                        let (joints, rawWeights) = jointsAndWeights
                        // Some assets export overlapping full-strength influences.
                        // Keep the skinning blend affine by normalizing per vertex.
                        let total = rawWeights.sum()
                        let weights = total > 0 ? rawWeights / total : rawWeights
                        partialResult.append(MeshJointInfluence(jointIndex: Int(joints[0]), weight: weights[0]))
                        partialResult.append(MeshJointInfluence(jointIndex: Int(joints[1]), weight: weights[1]))
                        partialResult.append(MeshJointInfluence(jointIndex: Int(joints[2]), weight: weights[2]))
                        partialResult.append(MeshJointInfluence(jointIndex: Int(joints[3]), weight: weights[3]))
                    }
                }

                let influences = jointInfluences(forJoints: jointsArray, weights: weightsArray)
                part.jointInfluences = MeshResource.JointInfluences(influences: MeshBuffers.JointInfluences(influences),
                                                                    influencesPerVertex: weightsPerVertex)
                part.skeletonID = skeletonID
            }
        }
        #endif

        // TODO: Support explicit bitangents and other user attributes?

        let indices = indexData.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
        part.triangleIndices = MeshBuffers.TriangleIndices(indices)

        return part
    }

    #if compiler(>=6.4) && (os(macOS) || os(iOS) || os(visionOS)) && !targetEnvironment(simulator)
    @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
    @MainActor func convert(splatPrimitive gltfPrimitive: GLTFPrimitive) throws -> (GaussianSplatResource, BoundingBox) {
        guard let positionAttribute = gltfPrimitive.attribute(forName: GLTFAttributeSemantic.position.rawValue) else {
            throw NSError(domain: GLTFErrorDomain,
                          code: GLTFErrorCodeRequiredAttributeMissing,
                          userInfo: [ NSLocalizedDescriptionKey : "A Gaussian splatting primitive did not contain required attribute POSITION" ])
        }
        guard let rotationAttribute = gltfPrimitive.attribute(forName: GLTFGaussianSplattingAttribute.rotation.rawValue) else {
            throw NSError(domain: GLTFErrorDomain,
                          code: GLTFErrorCodeRequiredAttributeMissing,
                          userInfo: [ NSLocalizedDescriptionKey : "A Gaussian splatting primitive did not contain required attribute KHR_gaussian_splatting:ROTATION" ])
        }
        guard let scaleAttribute = gltfPrimitive.attribute(forName: GLTFGaussianSplattingAttribute.scale.rawValue) else {
            throw NSError(domain: GLTFErrorDomain,
                          code: GLTFErrorCodeRequiredAttributeMissing,
                          userInfo: [ NSLocalizedDescriptionKey : "A Gaussian splatting primitive did not contain required attribute KHR_gaussian_splatting:SCALE" ])
        }
        guard let opacityAttribute = gltfPrimitive.attribute(forName: GLTFGaussianSplattingAttribute.opacity.rawValue) else {
            throw NSError(domain: GLTFErrorDomain,
                          code: GLTFErrorCodeRequiredAttributeMissing,
                          userInfo: [ NSLocalizedDescriptionKey : "A Gaussian splatting primitive did not contain required attribute KHR_gaussian_splatting:OPACITY" ])
        }
        let splatCount = positionAttribute.accessor.count
        let positionBuffer = try makeSplatBuffer(for: positionAttribute.accessor)
        let rotationBuffer = try makeRotationBuffer(for: rotationAttribute.accessor)
        let scaleBuffer    = try makeSplatBuffer(for: scaleAttribute.accessor)
        let opacityBuffer  = try makeSplatBuffer(for: opacityAttribute.accessor)
        let sphericalHarmonics = try packedSphericalHarmonics(for: gltfPrimitive)
        let resource = try GaussianSplatResource(.init(count: splatCount,
                                                       position: .init(buffer: positionBuffer,
                                                                       format: .float3,
                                                                       stride: MemoryLayout<Float>.stride * 3,
                                                                       offset: 0),
                                                       scale: .init(buffer: scaleBuffer,
                                                                    format: .float3,
                                                                    stride: MemoryLayout<Float>.stride * 3,
                                                                    offset: 0),
                                                       rotation: .init(buffer: rotationBuffer,
                                                                       format: .float4,
                                                                       stride: MemoryLayout<Float>.stride * 4,
                                                                       offset: 0),
                                                       opacity: .init(buffer: opacityBuffer,
                                                                      format: .float,
                                                                      stride: MemoryLayout<Float>.stride,
                                                                      offset: 0),
                                                       sphericalHarmonics: sphericalHarmonics))
        if let gs = gltfPrimitive.gaussianSplatting {
            let colorSpace = gs.colorSpace == .rec709Linear ? CGColorSpace.linearSRGB : CGColorSpace.sRGB
            resource.colorSpace = CGColorSpace(name: colorSpace)!
            // These values are the defaults for KHR_gaussian_splatting and can be updated
            // if and when other splatting extensions introduce new supported values.
            resource.projectionMode = .perspective
            resource.sortingMode = .distance
            resource.scaleActivation = .identity
            resource.opacityActivation = .identity
        }
        let minVals = positionAttribute.accessor.minValues.map(\.floatValue)
        let maxVals = positionAttribute.accessor.maxValues.map(\.floatValue)
        let bounds = (minVals.count == 3 && maxVals.count == 3)
            ? BoundingBox(min: SIMD3<Float>(minVals), max: SIMD3<Float>(maxVals))
            : BoundingBox()
        return (resource, bounds)
    }

    @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
    @MainActor func packedSphericalHarmonics(for gltfPrimitive: GLTFPrimitive) throws ->
        (GaussianSplatResource.BufferDescriptor, GaussianSplatResource.SphericalHarmonicDegree)
    {
        guard let dcAttribute = gltfPrimitive.attribute(forName: GLTFGaussianSplattingAttribute.shDegree0Coeff0.rawValue) else {
            throw NSError(domain: GLTFErrorDomain,
                          code: GLTFErrorCodeRequiredAttributeMissing,
                          userInfo: [ NSLocalizedDescriptionKey : "A Gaussian splatting primitive did not contain required attribute KHR_gaussian_splatting:SH_DEGREE_0_COEF_0" ])
        }
        let splatCount = dcAttribute.accessor.count
        var degree = 0
        var coeffAttrs: [GLTFAttribute] = [dcAttribute]
        // We already have our (required) DC attribute; now iterate to discover which
        // SH degrees have full sets of coefficients and add them to the list.
        for d in 1...3 {
            let coeffCount = d * 2 + 1
            let attrs = (0..<coeffCount).compactMap { c in
                gltfPrimitive.attribute(forName: "KHR_gaussian_splatting:SH_DEGREE_\(d)_COEF_\(c)")
            }
            guard attrs.count == coeffCount else { break }
            coeffAttrs.append(contentsOf: attrs)
            degree = d
        }
        let splatStride = coeffAttrs.count * MemoryLayout<Float>.stride * 3
        let shDescriptor = LowLevelBuffer.Descriptor(capacity: alignUp(splatCount * splatStride))
        let shBuffer = try LowLevelBuffer(descriptor: shDescriptor)
        shBuffer.replaceUnsafeMutableBytes { dst in
            let coeffViews = coeffAttrs.map { attr in
                PackedFloat3View(GLTFTransformPackedDataToFloat(GLTFPackedDataForAccessor(attr.accessor), attr.accessor))
            }
            // Interleave all available SH coefficients, packing by component, coefficient index, degree, and splat;
            // from most rapidly varying to slowest varying, i.e.: RGB_SH_0_0, RGB_SH_1_0, etc.
            for splatIdx in 0..<splatCount {
                for (attrIndex, view) in coeffViews.enumerated() {
                    let coeff = view[splatIdx]
                    let base = splatIdx * splatStride + attrIndex * MemoryLayout<Float>.stride * 3
                    dst.storeBytes(of: coeff.x, toByteOffset: base,     as: Float.self)
                    dst.storeBytes(of: coeff.y, toByteOffset: base + 4, as: Float.self)
                    dst.storeBytes(of: coeff.z, toByteOffset: base + 8, as: Float.self)
                }
            }
        }
        return (.init(buffer: shBuffer, format: .float3, stride: splatStride, offset: 0),
                .init(rawValue: UInt8(degree))!)
    }

    @available(macOS 26.0, iOS 26.0, tvOS 26.0, *)
    private func makeSplatBuffer(for accessor: GLTFAccessor, sizeMultiple: Int = 1) throws -> LowLevelBuffer {
        let floats = GLTFTransformPackedDataToFloat(GLTFPackedDataForAccessor(accessor), accessor)
        let descriptor = LowLevelBuffer.Descriptor(capacity: alignUp(floats.count), sizeMultiple: sizeMultiple)
        let buffer = try LowLevelBuffer(descriptor: descriptor)
        buffer.replaceUnsafeMutableBytes { dst in dst.copyBytes(from: floats) }
        return buffer
    }

    @available(macOS 26.0, iOS 26.0, tvOS 26.0, *)
    private func makeRotationBuffer(for accessor: GLTFAccessor) throws -> LowLevelBuffer {
        let count = accessor.count
        let floats = GLTFTransformPackedDataToFloat(GLTFPackedDataForAccessor(accessor), accessor)
        let descriptor = LowLevelBuffer.Descriptor(capacity: alignUp(floats.count), sizeMultiple: 16)
        let buffer = try LowLevelBuffer(descriptor: descriptor)
        buffer.replaceUnsafeMutableBytes { dst in
            floats.withUnsafeBytes { src in
                let floatSize = MemoryLayout<Float>.stride
                for i in 0..<count {
                    let base = i * floatSize * 4
                    let x = src.load(fromByteOffset: base,              as: Float.self)
                    let y = src.load(fromByteOffset: base + floatSize,  as: Float.self)
                    let z = src.load(fromByteOffset: base + floatSize * 2, as: Float.self)
                    let w = src.load(fromByteOffset: base + floatSize * 3, as: Float.self)
                    // Swizzle wxyz -> xyzw
                    dst.storeBytes(of: w, toByteOffset: base,              as: Float.self)
                    dst.storeBytes(of: x, toByteOffset: base + floatSize,  as: Float.self)
                    dst.storeBytes(of: y, toByteOffset: base + floatSize * 2, as: Float.self)
                    dst.storeBytes(of: z, toByteOffset: base + floatSize * 3, as: Float.self)
                }
            }
        }
        return buffer
    }
    #endif

    @MainActor func convert(material gltfMaterial: GLTFMaterial?,
                            context: GLTFRealityKitResourceContext,
                            options: [GLTFRKAssetOption : Any],
                            uvSets: inout [GLTFRealityKitUVSet]) throws -> any RealityKit.Material
    {
        guard let gltfMaterial = gltfMaterial else { return context.defaultMaterial }

        // Allocate UV buffers in material order so single-UV runtimes prefer base color.
        func makeTexture(for params: GLTFTextureParams, channels: GLTFRealityKitResourceContext.ColorMask,
                         semantic: TextureResource.Semantic) -> MaterialParameters.Texture? {
            guard var texture = context.texture(for: params, channels: channels, semantic: semantic) else { return nil }
            let set = GLTFRealityKitUVSet(params)
            if let index = uvSets.firstIndex(of: set) {
                texture.uvIndex = index
            } else if uvSets.count < GLTFRealityKitResourceContext.textureCoordinateSemantics.count {
                texture.uvIndex = uvSets.count
                uvSets.append(set)
            } else {
                // Falling back to channel zero would sample an unrelated UV set.
                return nil
            }
            return texture
        }

        let pbr = gltfMaterial.metallicRoughness
        var factor = pbr?.baseColorFactor ?? simd_float4(repeating: 1)
        let opacity = factor.w
        let masked = gltfMaterial.alphaMode == .mask
        let cutoff = gltfMaterial.alphaCutoff
        let texture = pbr?.baseColorTexture
        let source = texture?.texture
        let image = source?.basisUSource ?? source?.webpSource ?? source?.source
        // Compressed textures go directly to Metal, bypassing the CPU mask conversion.
        let bakeMask = masked && image != nil && image?.inferMediaType() != GLTFMediaTypeKTX2
        let color = texture.flatMap {
            makeTexture(for: $0, channels: bakeMask ? .mask(cutoff: cutoff, factor: opacity) : (masked ? .all : .rgb),
                            semantic: .color)
        }
        if masked && color == nil {
            factor.w = opacity >= cutoff ? 1 : 0
        } else if !masked || bakeMask {
            factor.w = 1
        }
        let tint = platformColor(for: factor)
        var blending = PhysicallyBasedMaterial.Blending.opaque
        if gltfMaterial.alphaMode == .blend {
            let alpha = texture.flatMap { makeTexture(for: $0, channels: .alpha, semantic: .scalar) }
            blending = .transparent(opacity: .init(scale: opacity, texture: alpha))
        }
        let threshold = masked ? cutoff : nil

        if gltfMaterial.isUnlit {
            var material = UnlitMaterial()
            material.color.tint = tint
            material.color.texture = color
            material.blending = blending
            material.opacityThreshold = threshold
            return material
        } else {
            var material = PhysicallyBasedMaterial()
            material.baseColor.tint = tint
            material.baseColor.texture = color
            if case .transparent(let coverage) = blending {
                // When our material is transparent, modulate specular by coverage. This dims specular
                // highlights according to the presence or absence of material. This somewhat reduces
                // the fidelity of materials that use alpha to represent translucency, but looks much
                // better on hair cards, etc.
                material.specular.texture = coverage.texture
                material.specular.scale *= coverage.scale
                // When desired, disable depth-write for transparent materials. This may introduce
                // depth artifacts from overlapping transparent surfaces, but tends to alleviate
                // other depth artifacts due to incorrect occlusion.
                #if compiler(>=6.0)
                if #available(macOS 15.0, iOS 18.0, visionOS 2.0, tvOS 26.0, *) {
                    if let wantsWriteDepth = (options[GLTFRKAssetOption.alphaBlendedMaterialsWriteDepth] as? NSNumber)?.boolValue {
                        material.writesDepth = wantsWriteDepth
                    }
                }
                #endif
            }
            if let specular = gltfMaterial.specular {
                // RealityKit's notion of specular is scalar and does not allow for an independent specular tint,
                // so we bake down while preserving what we can from glTF's specular/specularColor factors/textures.
                let strength = specular.specularTexture
                let tint = specular.specularColorTexture
                let weights = specular.specularColorFactor * SIMD3<Float>(0.2126, 0.7152, 0.0722)
                let scale = material.specular.scale * specular.specularFactor
                material.specular.scale = min(1, scale * weights.sum())
                if material.specular.texture == nil {
                    let packed = strength.map { map in
                        guard let tint else { return false }
                        return map.texture === tint.texture && GLTFRealityKitUVSet(map) == GLTFRealityKitUVSet(tint)
                    } ?? false
                    if let tint,
                       strength == nil || packed,
                       tint.texture.basisUSource == nil,
                       tint.texture.source?.inferMediaType() != GLTFMediaTypeKTX2,
                       let map = makeTexture(for: tint, channels: .specular(weights: weights * scale, useAlpha: packed), semantic: .scalar)
                    {
                        material.specular.scale = 1
                        material.specular.texture = map
                    } else if let strength {
                        material.specular.texture = makeTexture(for: strength, channels: .alpha, semantic: .scalar)
                    }
                }
            }
            material.blending = blending
            material.opacityThreshold = threshold
            if let metallicRoughness = pbr {
                material.roughness.scale = metallicRoughness.roughnessFactor
                material.metallic.scale = metallicRoughness.metallicFactor
                if let metallicRoughnessTexture = metallicRoughness.metallicRoughnessTexture {
                    material.roughness.texture = makeTexture(for: metallicRoughnessTexture,
                                                                 channels: .green,
                                                                 semantic: .scalar)
                    material.metallic.texture = makeTexture(for: metallicRoughnessTexture,
                                                                channels: .blue,
                                                                semantic: .scalar)
                }
            }
            if let normal = gltfMaterial.normalTexture {
                material.normal.texture = makeTexture(for: normal, channels: .all, semantic: .normal)
            }
            if let emissive = gltfMaterial.emissive {
                material.emissiveIntensity = emissive.emissiveStrength
                if let emissiveTexture = emissive.emissiveTexture {
                    material.emissiveColor.texture = makeTexture(for: emissiveTexture,
                                                                     channels: .all,
                                                                     semantic: .color)
                }
            }
            if let occlusion = gltfMaterial.occlusionTexture {
                material.ambientOcclusion.texture = makeTexture(for: occlusion, channels: .red, semantic: .scalar)
            }
            if let clearcoat = gltfMaterial.clearcoat {
                material.clearcoat.scale = clearcoat.clearcoatFactor
                if let clearcoatTexture = clearcoat.clearcoatTexture {
                    material.clearcoat.texture = makeTexture(for: clearcoatTexture, channels: .red, semantic: .raw)
                }
                material.clearcoatRoughness.scale = clearcoat.clearcoatRoughnessFactor
                if let clearcoatRoughnessTexture = clearcoat.clearcoatRoughnessTexture {
                    material.clearcoatRoughness.texture = makeTexture(for: clearcoatRoughnessTexture,
                                                                          channels: .green,
                                                                          semantic: .raw)
                }
            }
            if let sheen = gltfMaterial.sheen {
                let factor = sheen.sheenColorFactor
                let tint = platformColor(for: simd_make_float4(factor, 1))
                // Alpha may contain sheen roughness, which RealityKit doesn't expose.
                let texture = sheen.sheenColorTexture.flatMap {
                    makeTexture(for: $0, channels: .rgb, semantic: .color)
                }
                material.sheen = .init(tint: tint, texture: texture)
            }
            material.faceCulling = gltfMaterial.isDoubleSided ? .none : .back
            return material
        }
    }

    @available(macOS 12.0, iOS 15.0, visionOS 2.0, *)
    func convert(spotLight gltfLight: GLTFLight) -> SpotLightComponent {
        let light = SpotLightComponent(color: platformColor(for: simd_make_float4(gltfLight.color, 1.0)),
                                       intensity: gltfLight.intensity,
                                       innerAngleInDegrees: GLTFDegFromRad(gltfLight.innerConeAngle),
                                       outerAngleInDegrees: GLTFDegFromRad(gltfLight.outerConeAngle),
                                       attenuationRadius: gltfLight.range)
        return light
    }

    @available(macOS 12.0, iOS 15.0, visionOS 2.0, *)
    func convert(pointLight gltfLight: GLTFLight) -> PointLightComponent {
        let light = PointLightComponent(color:platformColor(for: simd_make_float4(gltfLight.color, 1.0)),
                                        intensity: gltfLight.intensity,
                                        attenuationRadius:gltfLight.range)
        return light
    }

    @available(macOS 12.0, iOS 15.0, visionOS 2.0, *)
    func convert(directionalLight gltfLight: GLTFLight) -> DirectionalLightComponent {
        #if os(visionOS)
        let light = DirectionalLightComponent(color: platformColor(for: simd_make_float4(gltfLight.color, 1.0)),
                                              intensity: gltfLight.intensity)
        #else
        let light = DirectionalLightComponent(color: platformColor(for: simd_make_float4(gltfLight.color, 1.0)),
                                              intensity: gltfLight.intensity,
                                              isRealWorldProxy: false)
        #endif
        return light
    }

    func convert(camera gltfCamera: GLTFCamera) -> Component? {
        if let perspective = gltfCamera.perspective {
            let camera = PerspectiveCameraComponent(near: gltfCamera.zNear,
                                                    far: gltfCamera.zFar,
                                                    fieldOfViewInDegrees: GLTFDegFromRad(perspective.yFOV))
            return camera
        }

        #if compiler(>=6.0)
        if #available(macOS 15, iOS 18, tvOS 26, visionOS 2, *) {
            if let ortho = gltfCamera.orthographic {
                var camera = OrthographicCameraComponent()
                camera.near = gltfCamera.zNear
                camera.far = gltfCamera.zFar
                if ortho.xMag > ortho.yMag {
                    camera.scaleDirection = .horizontal
                    camera.scale = 2 * ortho.xMag
                } else {
                    camera.scaleDirection = .vertical
                    camera.scale = 2 * ortho.yMag
                }
                return camera
            }
        }
        #endif

        return nil
    }

    #if compiler(>=6.0)
    @available(macOS 15.0, iOS 18.0, visionOS 2.0, *)
    private func visibilityAnimations(_ sampler: GLTFAnimationSampler, path: BindTarget.EntityPath,
                                      clipEnd: TimeInterval) -> [AnimationDefinition] {
        guard sampler.interpolationMode == .step, sampler.output.componentType == .unsignedByte,
              sampler.output.dimension == .scalar, let times = packedFloatArray(for: sampler.input),
              let first = times.first, let last = times.last, first >= 0, last.isFinite,
              zip(times, times.dropFirst()).allSatisfy(<) else { return [] }
        let values = GLTFPackedDataForAccessor(sampler.output)
        guard values.count == times.count else { return [] }

        // Run actions on the scene root so even a disabled target can be enabled.
        // Separate held intervals let RealityKit re-enter a key when seeking backwards.
        let end = max(Double(last), clipEnd)
        var tracks = [AnimationDefinition]()
        for i in times.indices {
            let start = i == 0 ? 0 : Double(times[i])
            let next = i + 1 < times.count ? Double(times[i + 1]) : end
            var duration = next - start
            if i + 1 < times.count && next == end {
                // RealityKit keeps the preceding event active at the inclusive clip endpoint.
                duration -= min(0.0001, duration / 2)
            }
            let action = SetEntityEnabledAction(targetEntity: .entityPath(path), isEnabled: values[i] != 0)
            let track = ActionAnimation(for: action, events: [.init(startTime: start, duration: duration)])
            // At a repeat boundary, apply the outgoing terminal key before the new first key.
            if start == end {
                tracks.insert(track, at: 0)
            } else {
                tracks.append(track)
            }
        }
        return tracks
    }

    @available(macOS 15.0, iOS 18.0, visionOS 2.0, *)
    private func weightAnimation(_ sampler: GLTFAnimationSampler, names: [String],
                                 path: BindTarget.EntityPath) -> AnimationDefinition? {
        let mode = sampler.interpolationMode
        let count = names.count
        let stride = mode == .cubic ? 3 * count : count
        guard count > 0, let times = packedFloatArray(for: sampler.input),
              let start = times.first, let end = times.last,
              let values = packedFloatArray(for: sampler.output),
              values.count == times.count * stride else { return nil }

        // Sample uniformly like transform animations, including the exact last key.
        let duration = end - start
        guard duration.isFinite, duration >= 0, duration * 30 < Float(Int.max) else { return nil }
        let intervals = max(times.count - 1, Int(ceil(duration * 30)))
        let interval = intervals > 0 ? duration / Float(intervals) : 1 / 30
        guard interval > 0 else { return nil }
        var key = 0
        var frames = [BlendShapeWeights]()
        for frame in 0...intervals {
            let time = frame == intervals ? end : start + Float(frame) * interval
            while key + 1 < times.count && times[key + 1] <= time {
                key += 1
            }
            // Cubic keys contain three vectors of weights (in tangent, value, out tangent).
            let base = key * stride + (mode == .cubic ? count : 0)
            if mode == .step || key + 1 == times.count {
                frames.append(BlendShapeWeights(values[base..<(base + count)]))
                continue
            }
            let dt = times[key + 1] - times[key]
            let t = unlerp(times[key], times[key + 1], time)
            let c = GLTFCubicSplineCoefficients(t, dt)
            let weights = (base..<(base + count)).map { i -> Float in
                let a = values[i], b = values[i + stride]
                if mode != .cubic { return lerp(a, b, t) }
                let outgoing = values[i + count], incoming = values[i + stride - count]
                return c.x * a + c.y * outgoing + c.z * incoming + c.w * b
            }
            frames.append(BlendShapeWeights(weights))
        }
        return SampledAnimation(weightNames: names, frames: frames,
                                tweenMode: mode == .step ? .hold : .linear,
                                frameInterval: interval, bindTarget: path.blendShapeWeights(),
                                trimDuration: duration > 0 ? TimeInterval(duration) : nil,
                                delay: TimeInterval(start))
    }
    #endif

    func convert(animation: GLTFAnimation) throws -> AnimationResource? {
        let groupedChannels = animation.channels.reduce(into: [UUID : [GLTFAnimationChannel]]()) { partialResult, channel in
            guard let targetIdentifier = channel.target.node?.identifier else { return }
            if let _ = partialResult[targetIdentifier] {
                partialResult[targetIdentifier]! += [channel]
            } else {
                partialResult[targetIdentifier] = [channel]
            }
        }
        let name = animation.name ?? nameGenerator.nextUniqueName(prefix: "Animation")

        struct AnimatedJointData {
            var samplers = [UUID: GLTFTransformSampler]()
            var minTime: Float = 0
            var maxTime: Float = 0
            var sampleInterval: Float = 1 / 30.0
        }
        var jointAnimation = AnimatedJointData()
        var animations = [AnimationDefinition]()
        lazy var clipEnd = animation.channels.compactMap { $0.sampler.input.maxValues.first?.doubleValue }.max() ?? 0
        for (identifier, channels) in groupedChannels {
            guard let targetNode = channels.first?.target.node, let path = nodePaths[identifier] else { continue }
            #if compiler(>=6.0)
            if #available(macOS 15.0, iOS 18.0, visionOS 2.0, *),
               let channel = channels.first(where: { $0.target.path == GLTFAnimationPath.visible.rawValue }) {
                animations += visibilityAnimations(channel.sampler, path: path, clipEnd: clipEnd)
            }
            if #available(macOS 15.0, iOS 18.0, visionOS 2.0, *),
               let channel = channels.first(where: { $0.target.path == GLTFAnimationPath.weights.rawValue }),
               let names = targetNode.mesh?.blendShapeNames,
               let animation = weightAnimation(channel.sampler, names: names, path: path) {
                animations.append(animation)
            }
            #endif
            let translationChannel = channels.first { $0.target.path == GLTFAnimationPath.translation.rawValue }
            let rotationChannel = channels.first { $0.target.path == GLTFAnimationPath.rotation.rawValue }
            let scaleChannel = channels.first { $0.target.path == GLTFAnimationPath.scale.rawValue }
            guard translationChannel != nil || rotationChannel != nil || scaleChannel != nil else { continue }
            let transformSampler = GLTFTransformSampler(target: targetNode,
                                                        translationChannel: translationChannel,
                                                        rotationChannel: rotationChannel,
                                                        scaleChannel: scaleChannel,
                                                        maximumSampleInterval: 1 / 30.0) // TODO: Make sample interval an option
            if targetNode.isJoint {
                jointAnimation.samplers[identifier] = transformSampler
                jointAnimation.minTime = min(jointAnimation.minTime, transformSampler.startTime)
                jointAnimation.maxTime = max(jointAnimation.maxTime, transformSampler.endTime)
                jointAnimation.sampleInterval = min(jointAnimation.sampleInterval, transformSampler.recommendedSampleInterval)
            } else {
                let frames = stride(from: transformSampler.startTime,
                                    through: transformSampler.endTime,
                                    by: transformSampler.recommendedSampleInterval).map
                {
                    transformSampler.transform(at: $0)
                }
                let duration = transformSampler.endTime - transformSampler.startTime
                let sampledAnimation = SampledAnimation(frames: frames,
                                                        tweenMode: transformSampler.hasStepChannel ? .hold : .linear,
                                                        frameInterval: transformSampler.recommendedSampleInterval,
                                                        bindTarget: path.transform,
                                                        trimDuration: duration > 0 ? TimeInterval(duration) : nil,
                                                        delay: TimeInterval(transformSampler.startTime))
                animations.append(sampledAnimation)
            }
        }
        if !jointAnimation.samplers.isEmpty {
            let times = stride(from: jointAnimation.minTime, through: jointAnimation.maxTime,
                               by: jointAnimation.sampleInterval)
            let samples = jointAnimation.samplers.mapValues { sampler in
                times.map { sampler.transform(at: $0) }
            }
            let delay = TimeInterval(jointAnimation.minTime)
            for binding in skinBindings {
                let tracks = binding.joints.compactMap { joint -> (String, [Transform])? in
                    guard let name = joint.name, let frames = samples[joint.identifier] else { return nil }
                    if let root = binding.rootTransforms[joint.identifier] {
                        return (name, frames.map { Transform(matrix: root * $0.matrix) })
                    }
                    return (name, frames)
                }
                guard let first = tracks.first else { continue }
                let jointTransforms = first.1.indices.map { index in
                    JointTransforms(tracks.map { $0.1[index] })
                }
                let skeletalAnimation = SampledAnimation(jointNames: tracks.map { $0.0 },
                                                         frames: jointTransforms,
                                                         tweenMode: .linear, // TODO: Support .hold?
                                                         frameInterval: jointAnimation.sampleInterval,
                                                         bindTarget: binding.path.jointTransforms,
                                                         delay: delay)
                animations.append(skeletalAnimation)
            }
        }

        guard !animations.isEmpty else { return nil }
        let groupAnimation = AnimationGroup(group: animations, name: name)
        return try AnimationResource.generate(with: groupAnimation)
    }

    func platformColor(for vector: simd_float4) -> PlatformColor {
#if os(macOS)
        let components = [CGFloat(vector.x), CGFloat(vector.y), CGFloat(vector.z), CGFloat(vector.w)]
        let color = NSColor(colorSpace: colorSpace, components: components, count: components.count)
        return color
#else
        let components = [CGFloat(vector.x), CGFloat(vector.y), CGFloat(vector.z), CGFloat(vector.w)]
        let cgColor = CGColor(colorSpace: colorSpace, components: components)!
        let color = UIColor(cgColor: cgColor)
        return color
#endif
    }
}

#endif // compiler >=5.6
