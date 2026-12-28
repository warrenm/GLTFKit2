
#import "GLTFSceneKit.h"
#import "GLTFLogging.h"
#import "GLTFWorkflowHelper.h"

#import <SceneKit/ModelIO.h>
#import <simd/simd.h>

GLTFAssetLoadingOption const GLTFSCNAlphaBlendedMaterialsWriteDepth = @"GLTFSCNAlphaBlendedMaterialsWriteDepthKey";

NSString *const GLTFAssetPropertyKeyCopyright = @"GLTFAssetPropertyKeyCopyright";
NSString *const GLTFAssetPropertyKeyGenerator = @"GLTFAssetPropertyKeyGenerator";
NSString *const GLTFAssetPropertyKeyVersion = @"GLTFAssetPropertyKeyVersion";
NSString *const GLTFAssetPropertyKeyMinVersion = @"GLTFAssetPropertyKeyMinVersion";
NSString *const GLTFAssetPropertyKeyExtensionsUsed = @"GLTFAssetPropertyKeyExtensionsUsed";
NSString *const GLTFAssetPropertyKeyExtensionsRequired = @"GLTFAssetPropertyKeyExtensionsRequired";

static SCNFilterMode GLTFSCNFilterModeForMagFilter(GLTFMagFilter filter) {
    switch (filter) {
        case GLTFMagFilterNearest:
            return SCNFilterModeNearest;
        default:
            return SCNFilterModeLinear;
    }
}

static void GLTFSCNGetFilterModeForMinMipFilter(GLTFMinMipFilter filter,
                                                SCNFilterMode *outMinFilter,
                                                SCNFilterMode *outMipFilter)
{
    if (outMinFilter) {
        switch (filter) {
            case GLTFMinMipFilterNearest:
            case GLTFMinMipFilterNearestNearest:
            case GLTFMinMipFilterNearestLinear:
                *outMinFilter = SCNFilterModeNearest;
                break;
            case GLTFMinMipFilterLinear:
            case GLTFMinMipFilterLinearNearest:
            case GLTFMinMipFilterLinearLinear:
            default:
                *outMinFilter = SCNFilterModeLinear;
                break;
        }
    }
    if (outMipFilter) {
        switch (filter) {
            case GLTFMinMipFilterNearest:
            case GLTFMinMipFilterLinear:
            case GLTFMinMipFilterNearestNearest:
            case GLTFMinMipFilterLinearNearest:
                *outMipFilter = SCNFilterModeNearest;
                break;
            case GLTFMinMipFilterNearestLinear:
            case GLTFMinMipFilterLinearLinear:
            default:
                *outMipFilter = SCNFilterModeLinear;
                break;
        }
    }
}

static SCNWrapMode GLTFSCNWrapModeForMode(GLTFAddressMode mode) {
    switch (mode) {
        case GLTFAddressModeClampToEdge:
            return SCNWrapModeClamp;
        case GLTFAddressModeRepeat:
            return SCNWrapModeRepeat;
        case GLTFAddressModeMirroredRepeat:
            return SCNWrapModeMirror;
    }
}

static NSData *GLTFLineIndexData(NSData *indices, size_t count, size_t width, BOOL closed) {
    if (count < 2) { return nil; }
    size_t lineCount = closed ? count : count - 1;
    if (lineCount > SIZE_MAX / (2 * width)) { return nil; }
    size_t length = lineCount * 2 * width;
    uint8_t *lines = malloc(length);
    if (!lines) { return nil; }

    const uint8_t *source = indices.bytes;
    for (size_t i = 0; i < count - 1; ++i) {
        memcpy(lines + 2 * i * width, source + i * width, 2 * width);
    }
    if (closed) {
        memcpy(lines + length - 2 * width, source + (count - 1) * width, width);
        memcpy(lines + length - width, source, width);
    }
    return [NSData dataWithBytesNoCopy:lines length:length freeWhenDone:YES];
}

static NSData *GLTFTriangleFanIndexData(NSData *indices, size_t count, size_t width) {
    if (count < 3 || count - 2 > SIZE_MAX / (3 * width)) { return nil; }
    size_t length = (count - 2) * 3 * width;
    uint8_t *triangles = malloc(length);
    if (!triangles) { return nil; }

    const uint8_t *source = indices.bytes;
    for (size_t i = 0; i < count - 2; ++i) {
        uint8_t *triangle = triangles + 3 * i * width;
        memcpy(triangle, source, width);
        memcpy(triangle + width, source + (i + 1) * width, 2 * width);
    }
    return [NSData dataWithBytesNoCopy:triangles length:length freeWhenDone:YES];
}

static SCNGeometryElement *GLTFSCNGeometryElementForIndexData(NSData *indexData,
                                                              NSInteger indexCount,
                                                              size_t bytesPerIndex,
                                                              GLTFPrimitive *primitive) {
    // Expand implicit indices before converting strips, loops, or fans.
    if (!primitive.indices) {
        bytesPerIndex = sizeof(uint32_t);
        if (indexCount > UINT32_MAX || indexCount > SIZE_MAX / bytesPerIndex) { return nil; }
        size_t length = indexCount * bytesPerIndex;
        uint32_t *indices = malloc(length);
        if (!indices) { return nil; }
        for (NSInteger i = 0; i < indexCount; ++i) {
            indices[i] = (uint32_t)i;
        }
        indexData = [NSData dataWithBytesNoCopy:indices length:length freeWhenDone:YES];
    }
    if (indexCount > indexData.length / bytesPerIndex) { return nil; }

    NSData *finalIndexData = indexData;
    SCNGeometryPrimitiveType primitiveType;
    NSInteger primitiveCount;
    switch (primitive.primitiveType) {
        case GLTFPrimitiveTypePoints:
            primitiveType = SCNGeometryPrimitiveTypePoint;
            primitiveCount = indexCount;
            break;
        case GLTFPrimitiveTypeLines:
            primitiveType = SCNGeometryPrimitiveTypeLine;
            primitiveCount = indexCount / 2;
            break;
        case GLTFPrimitiveTypeLineLoop:
        case GLTFPrimitiveTypeLineStrip: {
            BOOL closed = primitive.primitiveType == GLTFPrimitiveTypeLineLoop;
            primitiveType = SCNGeometryPrimitiveTypeLine;
            primitiveCount = closed ? indexCount : indexCount - 1;
            finalIndexData = GLTFLineIndexData(indexData, indexCount, bytesPerIndex, closed);
            break;
        }
        case GLTFPrimitiveTypeTriangles:
            primitiveType = SCNGeometryPrimitiveTypeTriangles;
            primitiveCount = indexCount / 3;
            break;
        case GLTFPrimitiveTypeTriangleStrip:
            primitiveType = SCNGeometryPrimitiveTypeTriangleStrip;
            primitiveCount = indexCount - 2;
            break;
        case GLTFPrimitiveTypeTriangleFan:
            primitiveType = SCNGeometryPrimitiveTypeTriangles;
            primitiveCount = indexCount - 2;
            finalIndexData = GLTFTriangleFanIndexData(indexData, indexCount, bytesPerIndex);
            break;
        default:
            return nil;
    }
    if (!finalIndexData || primitiveCount <= 0) { return nil; }

    SCNGeometryElement *element = [SCNGeometryElement geometryElementWithData:finalIndexData
                                                                primitiveType:primitiveType
                                                               primitiveCount:primitiveCount
                                                                bytesPerIndex:bytesPerIndex];
    if (primitiveType == SCNGeometryPrimitiveTypePoint) {
        // 3.9.7. Point and Line Materials: "Points and Lines SHOULD have widths of 1px in viewport space."
        element.minimumPointScreenSpaceRadius = 1.0;
        element.maximumPointScreenSpaceRadius = 1.0;
    }
    return element;
}

static BOOL GLTFAccessorGetMinMaxScalarValues(GLTFAccessor *accessor, float *minValue, float *maxValue) {
    if (accessor == nil ||
        accessor.minValues == nil || accessor.minValues.count < 1 ||
        accessor.maxValues == nil || accessor.maxValues.count < 1)
    {
        return NO;
    }
    if (minValue) {
        *minValue = [accessor.minValues.firstObject floatValue];
    }
    if (maxValue) {
        *maxValue = [accessor.maxValues.firstObject floatValue];
    }
    return YES;
}

static NSString *GLTFSCNGeometrySourceSemanticForSemantic(NSString *name) {
    if ([name isEqualToString:GLTFAttributeSemanticPosition]) {
        return SCNGeometrySourceSemanticVertex;
    } else if ([name isEqualToString:GLTFAttributeSemanticNormal]) {
        return SCNGeometrySourceSemanticNormal;
    } else if ([name isEqualToString:GLTFAttributeSemanticTangent]) {
        return SCNGeometrySourceSemanticTangent;
    } else if ([name hasPrefix:@"TEXCOORD_"]) {
        return SCNGeometrySourceSemanticTexcoord;
    } else if ([name hasPrefix:@"COLOR_"]) {
        return SCNGeometrySourceSemanticColor;
    } else if ([name hasPrefix:@"JOINTS_"]) {
        return SCNGeometrySourceSemanticBoneIndices;
    } else if ([name hasPrefix:@"WEIGHTS_"]) {
        return SCNGeometrySourceSemanticBoneWeights;
    }
    return name;
}

static NSString *GLTFAttributeNameForSCNGeometrySourceSemantic(SCNGeometrySourceSemantic semantic, int channel) {
    if ([semantic isEqualToString:SCNGeometrySourceSemanticVertex]) {
        return GLTFAttributeSemanticPosition;
    } else if ([semantic isEqualToString:SCNGeometrySourceSemanticNormal]) {
        return GLTFAttributeSemanticNormal;
    } else if ([semantic isEqualToString:SCNGeometrySourceSemanticTangent]) {
        return GLTFAttributeSemanticTangent;
    } else if ([semantic isEqualToString:SCNGeometrySourceSemanticTexcoord]) {
        return [NSString stringWithFormat:@"TEXCOORD_%d", channel];
    } else if ([semantic isEqualToString:SCNGeometrySourceSemanticColor]) {
        return [NSString stringWithFormat:@"COLOR_%d", channel];
    } else if ([semantic isEqualToString:SCNGeometrySourceSemanticBoneIndices]) {
        return [NSString stringWithFormat:@"JOINTS_%d", channel];
    } else if ([semantic isEqualToString:SCNGeometrySourceSemanticBoneWeights]) {
        return [NSString stringWithFormat:@"WEIGHTS_%d", channel];
    }
    // We can't meaningfully map SCNGeometrySourceSemanticVertexCrease or SCNGeometrySourceSemanticEdgeCrease
    return semantic;
}

static void GLTFConfigureSCNMaterialProperty(SCNMaterialProperty *property, GLTFTextureParams *textureParams) {
    static GLTFTextureSampler *defaultSampler = nil;
    if (defaultSampler == nil) {
        defaultSampler = [GLTFTextureSampler new];
        defaultSampler.magFilter = GLTFMagFilterLinear;
        defaultSampler.minMipFilter = GLTFMinMipFilterLinearLinear;
        defaultSampler.wrapS = GLTFAddressModeRepeat;
        defaultSampler.wrapT = GLTFAddressModeRepeat;
    }
    GLTFTextureSampler *sampler = textureParams.texture.sampler ?: defaultSampler;
    property.intensity = textureParams.scale;
    property.magnificationFilter = GLTFSCNFilterModeForMagFilter(sampler.magFilter);
    SCNFilterMode minFilter, mipFilter;
    GLTFSCNGetFilterModeForMinMipFilter(sampler.minMipFilter, &minFilter, &mipFilter);
    property.minificationFilter = minFilter;
    property.mipFilter = mipFilter;
    property.wrapS = GLTFSCNWrapModeForMode(sampler.wrapS);
    property.wrapT = GLTFSCNWrapModeForMode(sampler.wrapT);
    property.mappingChannel = textureParams.texCoord;
    if (textureParams.transform) {
        property.contentsTransform = SCNMatrix4FromMat4(textureParams.transform.matrix);
        if (textureParams.transform.hasTexCoord) {
            property.mappingChannel = textureParams.transform.texCoord;
        }
    }
}

static NSData *GLTFPackedUInt16DataFromPackedUInt8(const UInt8 *bytes, size_t count) {
    size_t bufferSize = sizeof(UInt16) * count;
    UInt16 *shorts = malloc(bufferSize);
    if (!shorts) { return nil; }
    // This is begging to be parallelized. Can this be done with Accelerate?
    for (size_t i = 0; i < count; ++i) {
        shorts[i] = (UInt16)bytes[i];
    }
    return [NSData dataWithBytesNoCopy:shorts length:bufferSize freeWhenDone:YES];
}

static BOOL GLTFSCNNativelySupportsAccessor(GLTFAccessor *accessor, NSString *semanticName) {
    if ([semanticName isEqualToString:GLTFAttributeSemanticPosition]) {
        return (accessor.componentType == GLTFComponentTypeFloat) && (accessor.dimension == GLTFValueDimensionVector3);
    } else if ([semanticName isEqualToString:GLTFAttributeSemanticNormal]) {
        return (accessor.componentType == GLTFComponentTypeFloat) && (accessor.dimension == GLTFValueDimensionVector3);
    }  else if ([semanticName isEqualToString:GLTFAttributeSemanticTangent]) {
        return (accessor.componentType == GLTFComponentTypeFloat) && (accessor.dimension == GLTFValueDimensionVector4);
    } else if ([semanticName hasPrefix:@"TEXCOORD"]) {
        return (accessor.componentType == GLTFComponentTypeFloat) && (accessor.dimension == GLTFValueDimensionVector2);
    }  else if ([semanticName hasPrefix:@"COLOR"]) {
        return (accessor.componentType == GLTFComponentTypeFloat) && (accessor.dimension == GLTFValueDimensionVector3 ||
                                                                      accessor.dimension == GLTFValueDimensionVector4);
    } else if ([semanticName hasPrefix:@"JOINTS"]) {
        return ((accessor.componentType == GLTFComponentTypeUnsignedShort || accessor.componentType == GLTFComponentTypeUnsignedByte) &&
                (accessor.dimension == GLTFValueDimensionVector4));
    } else if ([semanticName hasPrefix:@"WEIGHTS"]) {
        return (accessor.componentType == GLTFComponentTypeFloat) && (accessor.dimension == GLTFValueDimensionVector4);
    }
    return NO;
}

static SCNGeometrySource *GLTFSCNGeometrySourceForAccessor(GLTFAccessor *accessor, NSString *semanticName) {
    size_t bytesPerComponent = GLTFBytesPerComponentForComponentType(accessor.componentType);
    size_t componentCount = GLTFComponentCountForDimension(accessor.dimension);
    size_t elementSize = bytesPerComponent * componentCount;
    BOOL floatComponents = (accessor.componentType == GLTFComponentTypeFloat);
    NSData *attrData = GLTFPackedDataForAccessor(accessor);

    if (!GLTFSCNNativelySupportsAccessor(accessor, semanticName)) {
        attrData = GLTFTransformPackedDataToFloat(attrData, accessor);
        bytesPerComponent = sizeof(float);
        elementSize = bytesPerComponent * componentCount;
        floatComponents = YES;
    }

    if (attrData == nil || attrData.length == 0 || attrData.bytes == NULL) {
        GLTFLogWarning(@"[GLTFKit2] Not producing geometry source for empty accessor");
        return nil;
    }

    // Ensure linear sum of weights is equal to 1; this is required by the spec,
    // and SceneKit relies on this invariant as of iOS 12 and macOS Mojave.
    // TODO: Support multiple sets of weights, assuring that sum of weights across
    // all weight sets is 1.
    if ([semanticName isEqualToString:GLTFAttributeSemanticWeights0]) {
        if (componentCount != 4) {
            GLTFLogError(@"[GLTFKit2] Accessor for joint weights must be of VEC4 type");
            return nil;
        }
        for (int i = 0; i < accessor.count; ++i) {
            float *weights = (float *)(attrData.bytes + i * elementSize);
            float sum = weights[0] + weights[1] + weights[2] + weights[3];
            if (sum != 1.0f) {
                weights[0] /= sum;
                weights[1] /= sum;
                weights[2] /= sum;
                weights[3] /= sum;
            }
        }
    }

    // Prior to macOS 14.0 and iOS 17.0, hit-testing against nodes whose bone indices were in ushort format
    // did not work for GPU-skinned meshes. On older platforms, we transform from ushort indices to uchar
    // indices iff the transform is lossless (i.e., if all indices are < 256).
    if (@available(macOS 14.0, iOS 17.0, *)) {
    } else {
        if ([semanticName isEqualToString:GLTFAttributeSemanticJoints0] &&
            accessor.componentType == GLTFComponentTypeUnsignedShort)
        {
            size_t totalComponentCount = componentCount * accessor.count;
            const uint16_t *ushortIndices = attrData.bytes;
            BOOL canTransformLosslessly = YES;
            for (size_t i = 0; i < totalComponentCount; ++i) {
                if (ushortIndices[i] > 255) {
                    canTransformLosslessly = NO;
                    break;
                }
            }
            if (canTransformLosslessly) {
                uint8_t *ucharIndices = malloc(totalComponentCount * sizeof(uint8_t));
                for (size_t i = 0; i < totalComponentCount; ++i) {
                    ucharIndices[i] = ushortIndices[i];
                }
                attrData = [NSData dataWithBytesNoCopy:ucharIndices
                                                length:totalComponentCount * sizeof(uint8_t)
                                          freeWhenDone:YES];
                bytesPerComponent = sizeof(uint8_t);
                elementSize = bytesPerComponent * componentCount;
            } else {
                GLTFLogWarning(@"[GLTFKit2] Could not transform bone indices from ushort to uchar losslessly; hit-testing may not work as expected");
            }
        }
    }

    return [SCNGeometrySource geometrySourceWithData:attrData
                                            semantic:GLTFSCNGeometrySourceSemanticForSemantic(semanticName)
                                         vectorCount:accessor.count
                                     floatComponents:floatComponents
                                 componentsPerVector:componentCount
                                   bytesPerComponent:bytesPerComponent
                                          dataOffset:0
                                          dataStride:elementSize];
}

// A transform has one vector track. Morph weights have one scalar track per target.
static NSArray<NSArray *> *GLTFSCNSampleChannel(GLTFAnimationChannel *channel, NSMutableArray<NSNumber *> *keyTimes) {
    GLTFAnimationSampler *sampler = channel.sampler;
    BOOL weights = [channel.target.path isEqualToString:GLTFAnimationPathWeights];
    BOOL rotation = [channel.target.path isEqualToString:GLTFAnimationPathRotation];
    BOOL cubic = sampler.interpolationMode == GLTFInterpolationModeCubic;
    NSUInteger trackCount = weights ? channel.target.node.mesh.primitives.firstObject.targets.count : 1;
    NSUInteger width = weights ? trackCount : (rotation ? 4 : 3);
    NSUInteger keyCount = sampler.input.count;
    NSUInteger stride = width * (cubic ? 3 : 1);
    if (trackCount == 0 || keyCount == 0) {
        return nil;
    }

    NSData *input = GLTFPackedDataForAccessor(sampler.input);
    NSData *output = GLTFTransformPackedDataToFloat(GLTFPackedDataForAccessor(sampler.output), sampler.output);
    if (input.length != keyCount * sizeof(float) || output.length != keyCount * stride * sizeof(float)) {
        GLTFLogWarning(@"[GLTFKit2] Ignoring animation channel with inconsistent sample counts.");
        return nil;
    }
    const float *times = input.bytes;
    const float *values = output.bytes;
    float duration = times[keyCount - 1] - times[0];
    NSMutableArray<NSMutableArray *> *tracks = [NSMutableArray arrayWithCapacity:trackCount];
    for (NSUInteger i = 0; i < trackCount; ++i) {
        [tracks addObject:[NSMutableArray arrayWithCapacity:keyCount]];
    }

    // Core Animation can't accept explicit tangents. Subdivide each cubic segment
    // independently to retain the original keys, including closely spaced ones.
    for (NSUInteger k = 0; k < keyCount; ++k) {
        float dt = k + 1 < keyCount ? times[k + 1] - times[k] : 0;
        if (!isfinite(dt) || dt < 0 || dt * 30.0 >= (double)NSUIntegerMax) {
            return nil;
        }
        NSUInteger steps = cubic && dt > 0 ? MAX(2, ceil(dt * 30.0)) : 1;
        const float *value = values + k * stride + (cubic ? width : 0);
        for (NSUInteger step = 0; step < steps; ++step) {
            float t = (float)step / steps;
            float time = (times[k] - times[0]) + t * dt;
            [keyTimes addObject:@(duration > 0 ? time / duration : 0)];
            simd_float4 c = GLTFCubicSplineCoefficients(t, dt);
            simd_float4 vector = 0;
            for (NSUInteger i = 0; i < width; ++i) {
                float x = value[i];
                if (step > 0) {
                    x = c.x * x + c.y * value[width + i] +
                        c.z * value[2 * width + i] + c.w * value[3 * width + i];
                }
                if (weights) {
                    [tracks[i] addObject:@(x)];
                } else {
                    vector[i] = x;
                }
            }
            if (rotation) {
                if (cubic) {
                    vector = simd_normalize(vector);
                }
                SCNVector4 q = SCNVector4Make(vector.x, vector.y, vector.z, vector.w);
                [tracks[0] addObject:[NSValue valueWithSCNVector4:q]];
            } else if (!weights) {
                SCNVector3 v = SCNVector3Make(vector.x, vector.y, vector.z);
                [tracks[0] addObject:[NSValue valueWithSCNVector3:v]];
            }
        }
    }
    if (sampler.interpolationMode == GLTFInterpolationModeStep) {
        // Discrete key times describe interval boundaries, including the final end time.
        [keyTimes addObject:@1.0];
    }
    return tracks;
}

static NSArray<NSValue *> *GLTFSCNMatrix4ArrayFromAccessor(GLTFAccessor *accessor) {
    assert(accessor.componentType == GLTFComponentTypeFloat);
    assert(accessor.dimension == GLTFValueDimensionMatrix4);
    NSMutableArray *values = [NSMutableArray arrayWithCapacity:accessor.count];
    const void *bufferViewBaseAddr = accessor.bufferView.buffer.data.bytes + accessor.bufferView.offset;
    const size_t elementSize = sizeof(float) * 16;
    for (int i = 0; i < accessor.count; ++i) {
        const float *M = bufferViewBaseAddr + (i * (accessor.bufferView.stride ?: elementSize)) + accessor.offset;
        SCNMatrix4 m;
        m.m11 = M[ 0]; m.m12 = M[ 1]; m.m13 = M[ 2]; m.m14 = M[ 3];
        m.m21 = M[ 4]; m.m22 = M[ 5]; m.m23 = M[ 6]; m.m24 = M[ 7];
        m.m31 = M[ 8]; m.m32 = M[ 9]; m.m33 = M[10]; m.m34 = M[11];
        m.m41 = M[12]; m.m42 = M[13]; m.m43 = M[14]; m.m44 = M[15];
        NSValue *value = [NSValue valueWithSCNMatrix4:m];
        [values addObject:value];
    }
    return values;
}

@implementation GLTFSCNAnimation
@end

@implementation SCNScene (GLTFSceneKit)

+ (instancetype)sceneWithGLTFAsset:(GLTFAsset *)asset {
    GLTFSCNSceneSource *source = [[GLTFSCNSceneSource alloc] initWithAsset:asset];
    return source.defaultScene;
}

+ (instancetype)sceneWithGLTFAsset:(GLTFAsset *)asset options:(NSDictionary<GLTFSCNAssetOption, id> *)options {
    GLTFSCNSceneSource *source = [[GLTFSCNSceneSource alloc] initWithAsset:asset options:options];
    return source.defaultScene;
}

+ (instancetype)sceneWithGLTFAsset:(GLTFAsset *)asset applyingMaterialVariant:(GLTFMaterialVariant *)variant {
    GLTFSCNSceneSource *source = [[GLTFSCNSceneSource alloc] initWithAsset:asset applyingMaterialVariant:variant];
    return source.defaultScene;
}

@end

@interface GLTFSCNSceneSource () {
    NSMutableDictionary<NSUUID *, id> *_materialPropertyContentsCache;
}
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, copy) NSDictionary<GLTFSCNAssetOption, id> *options;
@property (nonatomic, copy) NSDictionary *properties;
@property (nonatomic, copy) NSArray<SCNMaterial *> *materials;
@property (nonatomic, copy) NSArray<SCNLight *> *lights;
@property (nonatomic, copy) NSArray<SCNCamera *> *cameras;
@property (nonatomic, copy) NSArray<SCNNode *> *nodes;
@property (nonatomic, copy) NSArray<SCNGeometry *> *geometries;
@property (nonatomic, copy) NSArray<SCNSkinner *> *skinners;
@property (nonatomic, copy) NSArray<SCNMorpher *> *morphers;
@property (nonatomic, copy) NSArray<SCNScene *> *scenes;
@property (nonatomic, copy) NSArray<GLTFSCNAnimation *> *animations;
@property (nonatomic, strong) SCNScene *defaultScene;
@property (nonatomic, strong) GLTFAsset *asset;
@property (nonatomic, nullable, strong) GLTFMaterialVariant *activeMaterialVariant;
@end

@implementation GLTFSCNSceneSource

- (instancetype)initWithAsset:(GLTFAsset *)asset {
    return [self initWithAsset:asset options:@{}];
}

- (instancetype)initWithAsset:(GLTFAsset *)asset options:(NSDictionary<GLTFSCNAssetOption, id> *)options {
    if (self = [super init]) {
        _device = MTLCreateSystemDefaultDevice();
        _asset = asset;
        _options = [options copy];
        [self convertAsset];
    }
    return self;
}

- (instancetype)initWithAsset:(GLTFAsset *)asset applyingMaterialVariant:(GLTFMaterialVariant *)variant {
    if (self = [super init]) {
        _device = MTLCreateSystemDefaultDevice();
        _asset = asset;
        _options = @{};
        _activeMaterialVariant = variant;
        [self convertAsset];
    }
    return self;
}

- (nullable id)propertyForKey:(NSString *)key {
    return _properties[key];
}

- (nullable id)materialPropertyContentsForTexture:(GLTFTexture *)texture {
    if (_materialPropertyContentsCache[texture.identifier] != nil) {
        return _materialPropertyContentsCache[texture.identifier];
    }
#ifdef GLTF_BUILD_WITH_KTX2
    if (texture.basisUSource) {
        id<MTLTexture> metalTexture = [texture.basisUSource newTextureWithDevice:self.device];
        _materialPropertyContentsCache[texture.identifier] = metalTexture;
        return metalTexture;
    }
#endif
    if (texture.webpSource) {
        CGImageRef webpCGImage = [texture.webpSource newCGImage];
        _materialPropertyContentsCache[texture.identifier] = (__bridge_transfer id)webpCGImage;
        return (__bridge id)webpCGImage;
    }
    CGImageRef cgImage = [texture.source newCGImage];
    if (cgImage) {
        _materialPropertyContentsCache[texture.identifier] = (__bridge_transfer id)cgImage;
        return (__bridge id)cgImage;
    } else {
        GLTFLogWarning(@"[GLTFKit2] Warning: Failed to create CGImage for material property. Will try to load as KTX2 as a last resort...");
        if ([[texture.source inferMediaType] isEqual:GLTFMediaTypeKTX2]) {
            id<MTLTexture> imageTexture = [texture.source newTextureWithDevice:self.device];
            _materialPropertyContentsCache[texture.identifier] = imageTexture;
            return imageTexture;
        }
    }
    GLTFLogWarning(@"[GLTFKit2] Error: Failed to create material property contents for texture.");
    return nil;
}

- (void)convertAsset {
    NSMutableDictionary *properties = [NSMutableDictionary dictionary];
    properties[GLTFAssetPropertyKeyCopyright] = self.asset.copyright;
    properties[GLTFAssetPropertyKeyGenerator] = self.asset.generator;
    properties[GLTFAssetPropertyKeyVersion] = self.asset.version;
    properties[GLTFAssetPropertyKeyMinVersion] = self.asset.minVersion;
    properties[GLTFAssetPropertyKeyExtensionsUsed] = self.asset.extensionsUsed;
    properties[GLTFAssetPropertyKeyExtensionsRequired] = self.asset.extensionsRequired;
    _properties = properties;

    _materialPropertyContentsCache = [NSMutableDictionary dictionary];

    CGColorSpaceRef colorSpaceLinearSRGB = CGColorSpaceCreateWithName(kCGColorSpaceLinearSRGB);

    SCNMaterial *defaultMaterial = [SCNMaterial material];
    defaultMaterial.lightingModelName = SCNLightingModelPhysicallyBased;
    defaultMaterial.locksAmbientWithDiffuse = YES;
    CGFloat defaultBaseColorFactor[] = { 1.0, 1.0, 1.0, 1.0 };
    defaultMaterial.diffuse.contents = (__bridge_transfer id)CGColorCreate(colorSpaceLinearSRGB, &defaultBaseColorFactor[0]);
    defaultMaterial.metalness.contents = @(1.0);
    defaultMaterial.roughness.contents = @(1.0);

    NSMutableArray<SCNMaterial *> *materials = [NSMutableArray array];
    for (GLTFMaterial *material in self.asset.materials) {
        SCNMaterial *scnMaterial = [SCNMaterial new];
        BOOL hasNonUnityBaseColorFactor = NO;
        scnMaterial.locksAmbientWithDiffuse = YES;
        if (material.isUnlit) {
            scnMaterial.lightingModelName = SCNLightingModelConstant;
        } else if (material.metallicRoughness || material.specularGlossiness) {
            scnMaterial.lightingModelName = SCNLightingModelPhysicallyBased;
        } else {
            scnMaterial.lightingModelName = SCNLightingModelBlinn;
        }
        simd_float4 baseColorFactor = simd_make_float4(1, 1, 1, 1);
        if (material.metallicRoughness) {
            //TODO: How to represent base color/emissive factor, etc., when textures are present?
            if (material.metallicRoughness.baseColorTexture) {
                GLTFTextureParams *baseColorTexture = material.metallicRoughness.baseColorTexture;
                SCNMaterialProperty *baseColorProperty = scnMaterial.diffuse;
                baseColorProperty.contents = [self materialPropertyContentsForTexture:baseColorTexture.texture];
                GLTFConfigureSCNMaterialProperty(baseColorProperty, baseColorTexture);
                baseColorFactor = material.metallicRoughness.baseColorFactor;
                if (baseColorFactor[0] != 1.0 || baseColorFactor[1] != 1.0 || baseColorFactor[2] != 1.0 || baseColorFactor[3] != 1.0) {
                    // SceneKit only supports scalar factors for material property intensities,
                    // so we need to use a shader modifier to modulate properly.
                    hasNonUnityBaseColorFactor = YES;
                }
            } else {
                SCNMaterialProperty *baseColorProperty = scnMaterial.diffuse;
                simd_float4 rgba = material.metallicRoughness.baseColorFactor;
                CGFloat rgbad[] = { rgba[0], rgba[1], rgba[2], rgba[3] };
                baseColorProperty.contents = (__bridge_transfer id)CGColorCreate(colorSpaceLinearSRGB, rgbad);
            }
            if (material.metallicRoughness.metallicRoughnessTexture) {
                GLTFTextureParams *metallicRoughnessTexture = material.metallicRoughness.metallicRoughnessTexture;
                id metallicRoughnessImage = [self materialPropertyContentsForTexture:metallicRoughnessTexture.texture];

                SCNMaterialProperty *metallicProperty = scnMaterial.metalness;
                metallicProperty.contents = metallicRoughnessImage;
                GLTFConfigureSCNMaterialProperty(metallicProperty, metallicRoughnessTexture);
                metallicProperty.textureComponents = SCNColorMaskBlue;
                metallicProperty.intensity = material.metallicRoughness.metallicFactor;

                SCNMaterialProperty *roughnessProperty = scnMaterial.roughness;
                roughnessProperty.contents = metallicRoughnessImage;
                GLTFConfigureSCNMaterialProperty(roughnessProperty, metallicRoughnessTexture);
                roughnessProperty.textureComponents = SCNColorMaskGreen;
                roughnessProperty.intensity = material.metallicRoughness.roughnessFactor;
            } else {
                SCNMaterialProperty *metallicProperty = scnMaterial.metalness;
                metallicProperty.contents = @(material.metallicRoughness.metallicFactor);
                SCNMaterialProperty *roughnessProperty = scnMaterial.roughness;
                roughnessProperty.contents = @(material.metallicRoughness.roughnessFactor);
            }
        } else if (material.specularGlossiness) {
            GLTFWorkflowHelper *workflowConverter = [[GLTFWorkflowHelper alloc] initWithSpecularGlossiness:material.specularGlossiness
                                                                                                    device:self.device];
            if (workflowConverter.baseColorTexture) {
                GLTFTextureParams *baseColorTexture = workflowConverter.baseColorTexture;
                SCNMaterialProperty *baseColorProperty = scnMaterial.diffuse;
                baseColorProperty.contents = [workflowConverter.baseColorTexture.texture.source newTextureWithDevice:self.device];
                GLTFConfigureSCNMaterialProperty(baseColorProperty, baseColorTexture);
                baseColorFactor = workflowConverter.baseColorFactor;
                if (baseColorFactor[0] != 1.0 || baseColorFactor[1] != 1.0 || baseColorFactor[2] != 1.0 || baseColorFactor[3] != 1.0) {
                    // SceneKit only supports scalar factors for material property intensities,
                    // so we need to use a shader modifier to modulate properly.
                    hasNonUnityBaseColorFactor = YES;
                }
            } else {
                SCNMaterialProperty *baseColorProperty = scnMaterial.diffuse;
                simd_float4 rgba = workflowConverter.baseColorFactor;
                CGFloat rgbad[] = { rgba[0], rgba[1], rgba[2], rgba[3] };
                baseColorProperty.contents = (__bridge_transfer id)CGColorCreate(colorSpaceLinearSRGB, rgbad);
            }
            if (workflowConverter.metallicRoughnessTexture) {
                GLTFTextureParams *metallicRoughnessTexture = workflowConverter.metallicRoughnessTexture;
                id metallicRoughnessImage = [workflowConverter.metallicRoughnessTexture.texture.source newTextureWithDevice:self.device];

                SCNMaterialProperty *metallicProperty = scnMaterial.metalness;
                metallicProperty.contents = metallicRoughnessImage;
                GLTFConfigureSCNMaterialProperty(metallicProperty, metallicRoughnessTexture);
                metallicProperty.textureComponents = SCNColorMaskBlue;

                SCNMaterialProperty *roughnessProperty = scnMaterial.roughness;
                roughnessProperty.contents = metallicRoughnessImage;
                GLTFConfigureSCNMaterialProperty(roughnessProperty, metallicRoughnessTexture);
                roughnessProperty.textureComponents = SCNColorMaskGreen;
            } else {
                SCNMaterialProperty *metallicProperty = scnMaterial.metalness;
                metallicProperty.contents = @(workflowConverter.metallicFactor);
                SCNMaterialProperty *roughnessProperty = scnMaterial.roughness;
                roughnessProperty.contents = @(workflowConverter.roughnessFactor);
            }
        }
        if (material.normalTexture) {
            GLTFTextureParams *normalTexture = material.normalTexture;
            SCNMaterialProperty *normalProperty = scnMaterial.normal;
            normalProperty.contents = [self materialPropertyContentsForTexture:normalTexture.texture];
            GLTFConfigureSCNMaterialProperty(normalProperty, normalTexture);
        }
        if (material.emissive.emissiveTexture) {
            GLTFTextureParams *emissiveTexture = material.emissive.emissiveTexture;
            SCNMaterialProperty *emissiveProperty = scnMaterial.emission;
            emissiveProperty.contents = [self materialPropertyContentsForTexture:emissiveTexture.texture];
            // TODO: How to support emissive.emissiveStrength, emissiveFactor?
            GLTFConfigureSCNMaterialProperty(emissiveProperty, emissiveTexture);
        } else {
            SCNMaterialProperty *emissiveProperty = scnMaterial.emission;
            simd_float3 rgb = material.emissive.emissiveFactor;
            // TODO: Multiply in emissive.emissiveStrength?
            CGFloat rgbad[] = { rgb[0], rgb[1], rgb[2], 1.0 };
            emissiveProperty.contents = (__bridge_transfer id)CGColorCreate(colorSpaceLinearSRGB, &rgbad[0]);
        }
        if (material.occlusionTexture) {
            GLTFTextureParams *occlusionTexture = material.occlusionTexture;
            SCNMaterialProperty *occlusionProperty = scnMaterial.ambientOcclusion;
            occlusionProperty.contents = [self materialPropertyContentsForTexture:occlusionTexture.texture];
            GLTFConfigureSCNMaterialProperty(occlusionProperty, occlusionTexture);
            occlusionProperty.textureComponents = SCNColorMaskRed;
        }
        if (material.clearcoat) {
            if (@available(macOS 10.15, iOS 13.0, tvOS 13.0, *)) {
                if (material.clearcoat.clearcoatTexture) {
                    GLTFTextureParams *clearcoatTexture = material.clearcoat.clearcoatTexture;
                    SCNMaterialProperty *clearcoatProperty = scnMaterial.clearCoat;
                    clearcoatProperty.contents = [self materialPropertyContentsForTexture:clearcoatTexture.texture];
                    GLTFConfigureSCNMaterialProperty(clearcoatProperty, material.clearcoat.clearcoatTexture);
                } else {
                    scnMaterial.clearCoat.contents = @(material.clearcoat.clearcoatFactor);
                }
                if (material.clearcoat.clearcoatRoughnessTexture) {
                    GLTFTextureParams *clearcoatRoughnessTexture = material.clearcoat.clearcoatRoughnessTexture;
                    SCNMaterialProperty *clearcoatRoughnessProperty = scnMaterial.clearCoatRoughness;
                    clearcoatRoughnessProperty.contents = [self materialPropertyContentsForTexture:clearcoatRoughnessTexture.texture];
                    GLTFConfigureSCNMaterialProperty(clearcoatRoughnessProperty, material.clearcoat.clearcoatRoughnessTexture);
                } else {
                    scnMaterial.clearCoatRoughness.contents = @(material.clearcoat.clearcoatRoughnessFactor);
                }
                if (material.clearcoat.clearcoatNormalTexture) {
                    GLTFTextureParams *clearcoatNormalTexture = material.clearcoat.clearcoatNormalTexture;
                    SCNMaterialProperty *clearcoatNormalProperty = scnMaterial.clearCoatNormal;
                    clearcoatNormalProperty.contents = [self materialPropertyContentsForTexture:clearcoatNormalTexture.texture];
                    GLTFConfigureSCNMaterialProperty(clearcoatNormalProperty, material.clearcoat.clearcoatNormalTexture);
                }
            }
        }
        scnMaterial.name = material.name;

        scnMaterial.doubleSided = material.isDoubleSided;
        scnMaterial.blendMode = (material.alphaMode == GLTFAlphaModeBlend) ? SCNBlendModeAlpha : SCNBlendModeReplace;

        if (material.alphaMode == GLTFAlphaModeBlend) {
            // The glTF spec says that if a material is not double-sided, we must not render backfaces,
            // so we honor that, but also try to faithfully render two layers when possible.
            scnMaterial.transparencyMode = material.isDoubleSided ? SCNTransparencyModeDualLayer : SCNTransparencyModeSingleLayer;

            id blendedMaterialsWriteDepthValue = self.options[GLTFSCNAlphaBlendedMaterialsWriteDepth];
            if ([blendedMaterialsWriteDepthValue isKindOfClass:[NSNumber class]]) {
                scnMaterial.writesToDepthBuffer = [blendedMaterialsWriteDepthValue boolValue];
            }
        }

        NSMutableString *surfaceModifier = [NSMutableString stringWithString:@""];
        NSMutableString *fragmentModifier = [NSMutableString stringWithString:@""];
        NSString *unpremulSurfaceDiffuse = @"if (_surface.diffuse.a > 0.0f) {\n\t_surface.diffuse.rgb /= _surface.diffuse.a;\n}";

        switch (material.alphaMode) {
            case GLTFAlphaModeOpaque:
                [surfaceModifier appendString:unpremulSurfaceDiffuse];
                break;
            case GLTFAlphaModeMask:
                [surfaceModifier appendString:unpremulSurfaceDiffuse];
                [fragmentModifier appendFormat:@"if (_output.color.a < %f) {\n\tdiscard_fragment();\n}", material.alphaCutoff];
                break;
            case GLTFAlphaModeBlend:
                // TODO: Should alpha-blended materials get unpremultiplied?
                break;
        }

        if (hasNonUnityBaseColorFactor) {
            simd_float4 f = baseColorFactor;
            if (f[3] < 1.0f) {
                // SceneKit needs to be informed that this modifier can produce transparent fragments,
                // even if we expressly set the blend mode to alpha.
                surfaceModifier = [NSMutableString stringWithFormat:@"#pragma transparent\n#pragma body\n%@", surfaceModifier];
            }
            [surfaceModifier appendFormat:@"_surface.diffuse *= float4(%ff, %ff, %ff, %ff);\n", f[0], f[1], f[2], f[3]];
        }

        NSMutableDictionary *shaderModifiers = [NSMutableDictionary dictionary];
        if (surfaceModifier.length > 0) {
            shaderModifiers[SCNShaderModifierEntryPointSurface] = surfaceModifier;
        }
        if (fragmentModifier.length > 0) {
            shaderModifiers[SCNShaderModifierEntryPointFragment] = fragmentModifier;
        }
        scnMaterial.shaderModifiers = [shaderModifiers copy];

        [materials addObject:scnMaterial];
    }

    NSMutableDictionary <NSUUID *, SCNGeometry *> *geometryForIdentifiers = [NSMutableDictionary dictionary];
    NSMutableDictionary <NSUUID *, SCNGeometryElement *> *geometryElementForIdentifiers = [NSMutableDictionary dictionary];
    for (GLTFMesh *mesh in self.asset.meshes) {
        for (GLTFPrimitive *primitive in mesh.primitives) {
            SCNMaterial *material = nil;
            if (primitive.material) {
                NSInteger materialIndex = [self.asset.materials indexOfObject:primitive.material];
                if (materialIndex != NSNotFound) {
                    material = materials[materialIndex];
                }
            }
            if (self.activeMaterialVariant != nil) {
                GLTFMaterial *materialOverride = [primitive effectiveMaterialForVariant:self.activeMaterialVariant];
                if (materialOverride) {
                    NSInteger overrideMaterialIndex = [self.asset.materials indexOfObject:materialOverride];
                    material = materials[overrideMaterialIndex];
                }
            }
            GLTFAccessor *accessor = primitive.indices;
            NSInteger indexCount = accessor ? accessor.count : [primitive attributeForName:GLTFAttributeSemanticPosition].accessor.count;
            if (indexCount <= 0) { continue; }
            NSData *indexData = nil;
            size_t indexSize = sizeof(uint32_t);
            if (accessor) {
                if (accessor.componentType != GLTFComponentTypeUnsignedByte &&
                    accessor.componentType != GLTFComponentTypeUnsignedShort &&
                    accessor.componentType != GLTFComponentTypeUnsignedInt) { continue; }
                indexSize = GLTFBytesPerComponentForComponentType(accessor.componentType);
                GLTFBufferView *view = accessor.bufferView;
                NSData *buffer = view.buffer.data;
                if (view.offset < 0 || view.offset > buffer.length ||
                    view.length < 0 || view.length > buffer.length - view.offset ||
                    accessor.offset < 0 || accessor.offset > view.length ||
                    (view.stride && view.stride != indexSize) ||
                    indexCount > (view.length - accessor.offset) / indexSize) { continue; }

                const uint8_t *bytes = (const uint8_t *)buffer.bytes + view.offset + accessor.offset;
                if (indexSize == 1) {
                    indexData = GLTFPackedUInt16DataFromPackedUInt8(bytes, indexCount);
                    indexSize = sizeof(uint16_t);
                } else {
                    indexData = [NSData dataWithBytesNoCopy:(void *)bytes length:indexCount * indexSize freeWhenDone:NO];
                }
            }
            SCNGeometryElement *element = GLTFSCNGeometryElementForIndexData(indexData, indexCount, indexSize, primitive);
            if (!element) { continue; }
            geometryElementForIdentifiers[primitive.identifier] = element;

            NSMutableArray *geometrySources = [NSMutableArray array];
            for (GLTFAttribute *attribute in primitive.attributes) {
                if ([attribute.name isEqual:@"WEIGHTS_0"] || [attribute.name isEqual:@"JOINTS_0"]) {
                    // Omit joint indices and weights; these are stored later on the skinner
                    continue;
                }
                SCNGeometrySource *geometrySource = GLTFSCNGeometrySourceForAccessor(attribute.accessor, attribute.name);
                if (geometrySource) {
                    [geometrySources addObject:geometrySource];
                } else {
                    GLTFLogWarning(@"[GLTFKit2] Omitting invalid primitive attribute named %@", attribute.name);
                }
            }

            bool hasNormals = [primitive attributeForName:GLTFAttributeSemanticNormal];
            if (material.lightingModelName == SCNLightingModelPhysicallyBased && !hasNormals) {
                static dispatch_once_t warnOnce;
                dispatch_once(&warnOnce, ^{
                    GLTFLogWarning(@"[GLTFKit2] Primitive has a physically-based material but does not supply normals");
                });
            }

            SCNGeometry *geometry = [SCNGeometry geometryWithSources:geometrySources elements:@[element]];
            geometry.name = mesh.name;
            geometry.firstMaterial = material ?: defaultMaterial;
            geometryForIdentifiers[primitive.identifier] = geometry;
        }
    }

    NSMutableArray<SCNCamera *> *cameras = [NSMutableArray array];
    for (GLTFCamera *camera in self.asset.cameras) {
        SCNCamera *scnCamera = [SCNCamera camera];
        scnCamera.name = camera.name;
        if (camera.orthographic) {
            scnCamera.usesOrthographicProjection = YES;
            // This is a lossy transformation.
            scnCamera.orthographicScale = MAX(camera.orthographic.xMag, camera.orthographic.yMag);
        } else {
            scnCamera.usesOrthographicProjection = NO;
            scnCamera.fieldOfView = GLTFDegFromRad(camera.perspective.yFOV);
            scnCamera.projectionDirection = SCNCameraProjectionDirectionVertical;
            // No property for aspect ratio, so we drop it here.
        }
        scnCamera.zNear = camera.zNear;
        scnCamera.zFar = camera.zFar;
        [cameras addObject:scnCamera];
    }

    NSMutableArray *lights = [NSMutableArray array];
    for (GLTFLight *light in self.asset.lights) {
        SCNLight *scnLight = [SCNLight light];
        scnLight.name = light.name;
        CGFloat rgba[] = { light.color[0], light.color[1], light.color[2], 1.0 };
        scnLight.color = (__bridge_transfer id)CGColorCreate(colorSpaceLinearSRGB, rgba);
        switch (light.type) {
            case GLTFLightTypeDirectional:
                scnLight.intensity = light.intensity; // TODO: Convert from lux to lumens? How?
                break;
            case GLTFLightTypePoint:
                scnLight.intensity = light.intensity * LumensPerCandela;
                break;
            case GLTFLightTypeSpot:
                scnLight.intensity = light.intensity * LumensPerCandela;
                scnLight.spotInnerAngle = GLTFDegFromRad(light.innerConeAngle);
                scnLight.spotOuterAngle = GLTFDegFromRad(light.outerConeAngle);
                break;
        }
        if (light.type != GLTFLightTypeDirectional) {
            if (light.range > 0.0) {
                scnLight.attenuationStartDistance = 1e-5;
                scnLight.attenuationEndDistance = light.range;
                scnLight.attenuationFalloffExponent = 2.0;
            }
        }
        scnLight.castsShadow = YES;
        [lights addObject:scnLight];
    }

    NSMutableSet *legalizedNodeNames = [NSMutableSet set];
    // Legalize and unique GLTF node names. Node names should not contain periods in SceneKit because
    // Cocoa key paths are period-separated. Node names should also ideally be unique so that there
    // is no ambiguity in name-based animation key paths (e.g. "/Node.position")
    for (GLTFNode *node in self.asset.nodes) {
        NSString *legalizedName = [node.name stringByReplacingOccurrencesOfString:@"." withString:@"_"];
        if ([legalizedNodeNames containsObject:legalizedName]) {
            NSInteger uniqueIndex = 1;
            NSString *uniquedName = legalizedName;
            do {
                uniquedName = [NSString stringWithFormat:@"%@_%d", legalizedName, (int)uniqueIndex];
                ++uniqueIndex;
            } while ([legalizedNodeNames containsObject:uniquedName]);
            legalizedName = uniquedName;
        }
        [legalizedNodeNames addObject:legalizedName];
        node.name = legalizedName;
    }

    NSMutableDictionary<NSUUID *, SCNNode *> *nodesForIdentifiers = [NSMutableDictionary dictionary];
    for (GLTFNode *node in self.asset.nodes) {
        SCNNode *scnNode = [SCNNode node];
        scnNode.name = node.name;
        scnNode.hidden = !node.visible;
        scnNode.simdTransform = node.matrix;
        nodesForIdentifiers[node.identifier] = scnNode;
    }

    for (GLTFNode *node in self.asset.nodes) {
        SCNNode *scnNode = nodesForIdentifiers[node.identifier];
        for (GLTFNode *childNode in node.childNodes) {
            SCNNode *scnChildNode = nodesForIdentifiers[childNode.identifier];
            [scnNode addChildNode:scnChildNode];
        }
    }

    for (GLTFNode *node in self.asset.nodes) {
        SCNNode *scnNode = nodesForIdentifiers[node.identifier];

        if (node.camera) {
            NSInteger cameraIndex = [self.asset.cameras indexOfObject:node.camera];
            scnNode.camera = cameras[cameraIndex];
        }
        if (node.light) {
            NSInteger lightIndex = [self.asset.lights indexOfObject:node.light];
            scnNode.light = lights[lightIndex];
        }

        // This collection holds the nodes to which any skin on this node should be applied,
        // since we don't have a one-to-one mapping from nodes to meshes. It's also used to
        // apply morph targets to the correct primitives.
        NSMutableArray<SCNNode *> *geometryNodes = [NSMutableArray array];

        if (node.mesh) {
            NSArray<GLTFPrimitive *> *primitives = node.mesh.primitives;
            if (primitives.count == 1) {
                [geometryNodes addObject:scnNode];
            } else {
                for (int i = 0; i < primitives.count; ++i) {
                    SCNNode *geometryNode = [SCNNode node];
                    geometryNode.name = [NSString stringWithFormat:@"%@_primitive%02d", node.name, i];
                    [scnNode addChildNode:geometryNode];
                    [geometryNodes addObject:geometryNode];
                }
            }

            for (int i = 0; i < primitives.count; ++i) {
                GLTFPrimitive *primitive = primitives[i];
                SCNNode *geometryNode = geometryNodes[i];
                geometryNode.geometry = geometryForIdentifiers[primitive.identifier];
                if (!geometryNode.geometry) { continue; }

                if (primitive.targets.count > 0) {
                    // If the base mesh doesn't contain normals, use Model I/O to generate them
                    if ([geometryNode.geometry geometrySourcesForSemantic:SCNGeometrySourceSemanticNormal].count == 0) {
                        MDLMesh *mdlMesh = [MDLMesh meshWithSCNGeometry:geometryNode.geometry];
                        [mdlMesh addNormalsWithAttributeNamed:MDLVertexAttributeNormal creaseThreshold:0.0];
                        geometryNode.geometry = [SCNGeometry geometryWithMDLMesh:mdlMesh];
                    }

                    SCNGeometryElement *element = geometryElementForIdentifiers[primitive.identifier];
                    NSMutableArray<SCNGeometry *> *morphGeometries = [NSMutableArray arrayWithCapacity:primitive.targets.count];
                    int nameIndex = 0;
                    for (GLTFMorphTarget *target in primitive.targets) {
                        NSInteger targetAttributeCount = geometryNode.geometry.geometrySources.count;
                        NSMutableArray *targetSources = [NSMutableArray arrayWithCapacity:targetAttributeCount];
                        int texCoordChannel = 0, colorChannel = 0;
                        for (int j = 0; j < targetAttributeCount; ++j) {
                            SCNGeometrySource *baseSource = geometryNode.geometry.geometrySources[j];
                            NSString *sourceSemantic = baseSource.semantic;
                            int mappingChannel = 0;
                            if ([sourceSemantic isEqualToString:SCNGeometrySourceSemanticTexcoord]) {
                                mappingChannel = texCoordChannel++;
                            } else if ([sourceSemantic isEqualToString:SCNGeometrySourceSemanticColor]) {
                                mappingChannel = colorChannel++;
                            }
                            NSString *targetAttributeName = GLTFAttributeNameForSCNGeometrySourceSemantic(sourceSemantic,
                                                                                                          mappingChannel);
                            NSInteger targetAttributeIndex = NSNotFound;
                            for (int k = 0; k < target.count; ++k) {
                                if ([target[k].name isEqualToString:targetAttributeName]) {
                                    targetAttributeIndex = k;
                                    break;
                                }
                            }
                            if (targetAttributeIndex != NSNotFound) {
                                GLTFAccessor *targetAttributeAccessor = target[targetAttributeIndex].accessor;
                                SCNGeometrySource *targetSource = GLTFSCNGeometrySourceForAccessor(targetAttributeAccessor,
                                                                                                   targetAttributeName);
                                [targetSources addObject:targetSource];
                            }
                        }

                        SCNGeometry *targetGeometry = [SCNGeometry geometryWithSources:targetSources elements:@[element]];

                        if (nameIndex < node.mesh.targetNames.count) {
                            targetGeometry.name = node.mesh.targetNames[nameIndex];
                        }
                        ++nameIndex;
                        [morphGeometries addObject:targetGeometry];
                    }

                    SCNMorpher *scnMorpher = [SCNMorpher new];
                    scnMorpher.calculationMode = SCNMorpherCalculationModeAdditive;
                    scnMorpher.unifiesNormals = YES;
                    scnMorpher.targets = morphGeometries;
                    scnMorpher.weights = node.weights ?: node.mesh.weights;
                    geometryNode.morpher = scnMorpher;
                }
            }
        }

        if (node.skin) {
            NSMutableArray *bones = [NSMutableArray array];
            for (GLTFNode *jointNode in node.skin.joints) {
                SCNNode *bone = nodesForIdentifiers[jointNode.identifier];
                [bones addObject:bone];
            }
            NSArray *ibmValues = GLTFSCNMatrix4ArrayFromAccessor(node.skin.inverseBindMatrices);
            for (int i = 0; i < geometryNodes.count; ++i) {
                SCNNode *skinnedNode = geometryNodes[i];
                if (!skinnedNode.geometry) { continue; }
                GLTFPrimitive *sourcePrimitive = node.mesh.primitives[i];
                GLTFAttribute *weightsAttribute = [sourcePrimitive attributeForName:GLTFAttributeSemanticWeights0];
                SCNGeometrySource *boneWeights = GLTFSCNGeometrySourceForAccessor(weightsAttribute.accessor, 
                                                                                  weightsAttribute.name);
                GLTFAttribute *jointsAttribute = [sourcePrimitive attributeForName:GLTFAttributeSemanticJoints0];
                SCNGeometrySource *boneIndices = GLTFSCNGeometrySourceForAccessor(jointsAttribute.accessor, 
                                                                                  jointsAttribute.name);
                if ((boneIndices.vectorCount != boneWeights.vectorCount) ||
                    ((boneIndices.data.length / boneIndices.vectorCount / boneIndices.bytesPerComponent) !=
                     (boneWeights.data.length / boneWeights.vectorCount / boneWeights.bytesPerComponent))) {
                    // If these conditions fail, we won't be able to create a skinner, so don't bother
                    continue;
                }
                SCNSkinner *skinner = [SCNSkinner skinnerWithBaseGeometry:skinnedNode.geometry
                                                                    bones:bones
                                                boneInverseBindTransforms:ibmValues
                                                              boneWeights:boneWeights
                                                              boneIndices:boneIndices];
                if (node.skin.skeleton) {
                    skinner.skeleton = nodesForIdentifiers[node.skin.skeleton.identifier];
                }
                skinnedNode.skinner = skinner;
            }
        }
        if (node.meshInstances) {
            NSMutableArray *instanceNodes = [NSMutableArray arrayWithCapacity:node.meshInstances.instanceCount];
            for (int i = 0; i < node.meshInstances.instanceCount; ++i) {
                SCNNode *instanceNode = [scnNode clone];
                instanceNode.name = [NSString stringWithFormat:@"%@_instance%02d", scnNode.name, i];
                instanceNode.simdTransform = [node.meshInstances transformAtIndex:i];
                [instanceNodes addObject:instanceNode];
            }
            scnNode.geometry = nil;
            while (scnNode.childNodes.count > 0) {
                [scnNode.childNodes.firstObject removeFromParentNode];
            }
            for (int i = 0; i < instanceNodes.count; ++i) {
                [scnNode addChildNode:instanceNodes[i]];
            }
        }
    }

    BOOL reportNonZeroMinTimeAnimations = YES;
    NSMutableArray<GLTFSCNAnimation *> *animationPlayers = [NSMutableArray arrayWithCapacity:self.asset.animations.count];
    for (GLTFAnimation *animation in self.asset.animations) {
        NSMutableArray *caChannels = [NSMutableArray array];
        float minChannelTime = FLT_MAX, maxChannelTime = 0.0f;
        for (GLTFAnimationChannel *channel in animation.channels) {
            float channelMinKeyTime = 0.0f, channelMaxKeyTime = 0.0f;
            if (GLTFAccessorGetMinMaxScalarValues(channel.sampler.input, &channelMinKeyTime, &channelMaxKeyTime)) {
                minChannelTime = MIN(minChannelTime, channelMinKeyTime);
                maxChannelTime = MAX(maxChannelTime, channelMaxKeyTime);
            }
        }
        if (minChannelTime > 0.0f && reportNonZeroMinTimeAnimations) {
            GLTFLogInfo(@"[GLTFKit2] Asset has animation(s) containing only channels with non-zero start times. "
                        @"Any such animations will be adjusted to start at time 0. This will only be logged once per asset.");
            reportNonZeroMinTimeAnimations = NO;
        }
        for (GLTFAnimationChannel *channel in animation.channels) {
            if (!channel.target.node) {
                continue;
            }
            float channelMinKeyTime = 0.0f, channelMaxKeyTime = 0.0f;
            GLTFAccessorGetMinMaxScalarValues(channel.sampler.input, &channelMinKeyTime, &channelMaxKeyTime);
            NSMutableArray<NSNumber *> *keyTimes = [NSMutableArray array];
            NSArray<NSArray *> *tracks = GLTFSCNSampleChannel(channel, keyTimes);
            if (tracks.count == 0) {
                continue;
            }
            void (^addTrack)(NSString *, NSArray *) = ^(NSString *keyPath, NSArray *values) {
                CAKeyframeAnimation *track = [CAKeyframeAnimation animationWithKeyPath:keyPath];
                track.values = values;
                track.keyTimes = keyTimes;
                track.calculationMode = channel.sampler.interpolationMode == GLTFInterpolationModeStep ?
                                        kCAAnimationDiscrete : kCAAnimationLinear;
                track.beginTime = channelMinKeyTime - minChannelTime;
                track.duration = channelMaxKeyTime - channelMinKeyTime;
                track.fillMode = kCAFillModeBoth;
                [caChannels addObject:track];
            };

            SCNNode *node = nodesForIdentifiers[channel.target.node.identifier];
            NSString *path = channel.target.path;
            if ([path isEqualToString:GLTFAnimationPathWeights]) {
                NSArray<SCNNode *> *geometryNodes = node.geometry ? @[node] : node.childNodes;
                for (SCNNode *geometryNode in geometryNodes) {
                    if (!geometryNode.morpher) {
                        continue;
                    }
                    for (NSUInteger t = 0; t < tracks.count; ++t) {
                        NSString *keyPath = [NSString stringWithFormat:@"/%@.morpher.weights[%lu]",
                                             geometryNode.name, (unsigned long)t];
                        addTrack(keyPath, tracks[t]);
                    }
                }
            } else if ([path isEqualToString:GLTFAnimationPathTranslation]) {
                addTrack([NSString stringWithFormat:@"/%@.position", node.name], tracks.firstObject);
            } else if ([path isEqualToString:GLTFAnimationPathRotation]) {
                addTrack([NSString stringWithFormat:@"/%@.orientation", node.name], tracks.firstObject);
            } else if ([path isEqualToString:GLTFAnimationPathScale]) {
                addTrack([NSString stringWithFormat:@"/%@.scale", node.name], tracks.firstObject);
            } else {
                GLTFLogError(@"[GLTFKit2] Unknown animation channel path: %@.", path);
            }
        }
        if (caChannels.count == 0) {
            continue;
        }
        CAAnimationGroup *channelGroup = [CAAnimationGroup animation];
        channelGroup.animations = caChannels;
        channelGroup.duration = maxChannelTime - minChannelTime;
        channelGroup.repeatDuration = FLT_MAX;
        SCNAnimation *scnChannelGroup = [SCNAnimation animationWithCAAnimation:channelGroup];
        SCNAnimationPlayer *animationPlayer = [SCNAnimationPlayer animationPlayerWithAnimation:scnChannelGroup];
        GLTFSCNAnimation *gltfSCNAnimation = [GLTFSCNAnimation new];
        gltfSCNAnimation.name = animation.name;
        gltfSCNAnimation.animationPlayer = animationPlayer;
        [animationPlayers addObject:gltfSCNAnimation];
    }

    NSMutableArray *scenes = [NSMutableArray array];
    for (GLTFScene *scene in self.asset.scenes) {
        SCNScene *scnScene = [SCNScene scene];
        for (GLTFNode *rootNode in scene.nodes) {
            SCNNode *scnChildNode = nodesForIdentifiers[rootNode.identifier];
            [scnScene.rootNode addChildNode:scnChildNode];
        }
        [scenes addObject:scnScene];
    }

    CGColorSpaceRelease(colorSpaceLinearSRGB);

    _materials = [materials copy];
    _lights = [lights copy];
    _cameras = [cameras copy];
    _nodes = [nodesForIdentifiers allValues];
    _geometries = [geometryForIdentifiers allValues];
    _scenes = [scenes copy];
    _animations = [animationPlayers copy];

    if (self.asset.defaultScene) {
        NSInteger defaultSceneIndex = [self.asset.scenes indexOfObject:self.asset.defaultScene];
        if (defaultSceneIndex != NSNotFound) {
            _defaultScene = self.scenes[defaultSceneIndex];
        }
    } else if (self.scenes.count > 0) {
        _defaultScene = [self.scenes firstObject];
    } else {
        // Last resort. The asset doesn't contain any scenes but we're contractually obligated to return something.
        _defaultScene = [SCNScene scene];
    }

    [_materialPropertyContentsCache removeAllObjects];
}

@end
