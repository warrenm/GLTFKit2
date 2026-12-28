#import "GLTFAsset.h"

// SceneKit and Model I/O number UV channels consecutively. This function generates a per-primitive
// map from those channels to authored set indices, without allocating gaps.
static inline NSArray<GLTFAttribute *> *GLTFVertexAttributesForConversion(GLTFPrimitive *primitive,
                                                                         NSArray<NSNumber *> **texCoordSets) {
    NSMutableArray<GLTFAttribute *> *attributes = [NSMutableArray array];
    NSMutableArray<GLTFAttribute *> *uvs = [NSMutableArray array];
    for (GLTFAttribute *attribute in primitive.attributes) {
        if ([attribute.name hasPrefix:@"TEXCOORD_"]) {
            [uvs addObject:attribute];
        } else {
            [attributes addObject:attribute];
        }
    }
    [uvs sortUsingComparator:^NSComparisonResult(GLTFAttribute *a, GLTFAttribute *b) {
        return [a.name compare:b.name options:NSNumericSearch];
    }];
    NSMutableArray<NSNumber *> *sets = [NSMutableArray arrayWithCapacity:uvs.count];
    for (GLTFAttribute *uv in uvs) {
        [sets addObject:@([uv.name substringFromIndex:@"TEXCOORD_".length].integerValue)];
    }
    *texCoordSets = sets;
    [attributes addObjectsFromArray:uvs];
    return attributes;
}

static inline NSData *GLTFLineIndexData(NSData *indices, size_t count, size_t width, BOOL closed) {
    if (count < 2) {
        return nil;
    }
    size_t lineCount = closed ? count : count - 1;
    if (lineCount > SIZE_MAX / (2 * width)) {
        return nil;
    }
    size_t length = lineCount * 2 * width;
    uint8_t *lines = malloc(length);
    if (!lines) {
        return nil;
    }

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

static inline NSData *GLTFTriangleFanIndexData(NSData *indices, size_t count, size_t width) {
    if (count < 3 || count - 2 > SIZE_MAX / (3 * width)) {
        return nil;
    }
    size_t length = (count - 2) * 3 * width;
    uint8_t *triangles = malloc(length);
    if (!triangles) {
        return nil;
    }

    const uint8_t *source = indices.bytes;
    for (size_t i = 0; i < count - 2; ++i) {
        uint8_t *triangle = triangles + 3 * i * width;
        memcpy(triangle, source, width);
        memcpy(triangle + width, source + (i + 1) * width, 2 * width);
    }
    return [NSData dataWithBytesNoCopy:triangles length:length freeWhenDone:YES];
}

static inline NSData *GLTFTriangleStripIndexData(NSData *indices, size_t count, size_t width) {
    if (count < 3 || count - 2 > SIZE_MAX / (3 * width)) {
        return nil;
    }
    size_t length = (count - 2) * 3 * width;
    uint8_t *triangles = malloc(length);
    if (!triangles) {
        return nil;
    }
    const uint8_t *source = indices.bytes;
    for (size_t i = 0; i < count - 2; ++i) {
        uint8_t *triangle = triangles + 3 * i * width;
        size_t parity = i % 2;
        memcpy(triangle, source + (i + parity) * width, width);
        memcpy(triangle + width, source + (i + 1 - parity) * width, width);
        memcpy(triangle + 2 * width, source + (i + 2) * width, width);
    }
    return [NSData dataWithBytesNoCopy:triangles length:length freeWhenDone:YES];
}

typedef struct {
    GLTFPrimitiveType primitiveType;
    NSUInteger primitiveCount;
    size_t bytesPerIndex;
} GLTFIndexLayout;

static inline size_t GLTFIndexWidth(GLTFComponentType type) {
    switch (type) {
        case GLTFComponentTypeUnsignedByte:  return 1;
        case GLTFComponentTypeUnsignedShort: return 2;
        case GLTFComponentTypeUnsignedInt:   return 4;
        default: return 0;
    }
}

static inline BOOL GLTFIndexRangeFits(GLTFBufferView *view, NSInteger offset, size_t count, size_t width) {
    NSUInteger length = view.buffer.data.length;
    return width && view.offset >= 0 && view.offset <= length &&
           view.length >= 0 && view.length <= length - view.offset &&
           offset >= 0 && offset <= view.length && (!view.stride || view.stride == width) &&
           count <= (view.length - offset) / width;
}

static inline NSData *GLTFPackedIndices(GLTFAccessor *accessor, size_t width) {
    if (accessor.dimension != GLTFValueDimensionScalar || !width || accessor.count > SIZE_MAX / width) {
        return nil;
    }
    if (accessor.bufferView && !GLTFIndexRangeFits(accessor.bufferView, accessor.offset, accessor.count, width)) {
        return nil;
    }
    GLTFSparseStorage *sparse = accessor.sparse;
    if (sparse) {
        size_t sparseWidth = GLTFIndexWidth(sparse.indexComponentType);
        if (sparse.count <= 0 || sparse.count > accessor.count || sparse.count > INT_MAX ||
            !GLTFIndexRangeFits(sparse.indices, sparse.indexOffset, sparse.count, sparseWidth) ||
            !GLTFIndexRangeFits(sparse.values, sparse.valueOffset, sparse.count, width)) {
            return nil;
        }
        // Check destination indices before the accessor packer applies the sparse overrides.
        const uint8_t *bytes = (const uint8_t *)sparse.indices.buffer.data.bytes + sparse.indices.offset + sparse.indexOffset;
        for (NSInteger i = 0; i < sparse.count; ++i) {
            uint32_t index = 0;
            memcpy(&index, bytes + i * sparseWidth, sparseWidth);
            if (index >= accessor.count) {
                return nil;
            }
        }
    }
    NSData *data = GLTFPackedDataForAccessor(accessor);
    return data.length == accessor.count * width ? data : nil;
}

static inline NSData *GLTFIndexDataForPrimitive(GLTFPrimitive *primitive, size_t minimumWidth,
                                                GLTFIndexLayout *layout) {
    GLTFAccessor *accessor = primitive.indices;
    NSInteger count = accessor ? accessor.count : [primitive attributeForName:GLTFAttributeSemanticPosition].accessor.count;
    if (count <= 0) {
        return nil;
    }
    GLTFPrimitiveType type = primitive.primitiveType;
    NSInteger primitiveCount;
    switch (type) {
        case GLTFPrimitiveTypePoints:
            primitiveCount = count;
            break;
        case GLTFPrimitiveTypeLines:
            if (count % 2) {
                return nil;
            }
            primitiveCount = count / 2;
            break;
        case GLTFPrimitiveTypeLineLoop:
            primitiveCount = count;
            break;
        case GLTFPrimitiveTypeLineStrip:
            primitiveCount = count - 1;
            break;
        case GLTFPrimitiveTypeTriangles:
            if (count % 3) {
                return nil;
            }
            primitiveCount = count / 3;
            break;
        case GLTFPrimitiveTypeTriangleStrip:
        case GLTFPrimitiveTypeTriangleFan:
            primitiveCount = count - 2;
            break;
        default:
            return nil;
    }
    if (primitiveCount <= 0) {
        return nil;
    }

    size_t width = accessor ? GLTFIndexWidth(accessor.componentType) : sizeof(uint32_t);
    NSData *data;
    if (accessor) {
        data = GLTFPackedIndices(accessor, width);
        if (!data) {
            return nil;
        }
        if (width < minimumWidth) {
            if ((minimumWidth != 2 && minimumWidth != 4) || count > SIZE_MAX / minimumWidth) {
                return nil;
            }
            size_t length = count * minimumWidth;
            uint8_t *indices = calloc(1, length);
            if (!indices) {
                return nil;
            }
            const uint8_t *bytes = data.bytes;
            for (NSInteger i = 0; i < count; ++i) {
                memcpy(indices + i * minimumWidth, bytes + i * width, width);
            }
            width = minimumWidth;
            data = [NSData dataWithBytesNoCopy:indices length:length freeWhenDone:YES];
        }
    } else {
        if (count > UINT32_MAX || count > SIZE_MAX / width) {
            return nil;
        }
        uint32_t *indices = malloc(count * width);
        if (!indices) {
            return nil;
        }
        for (NSInteger i = 0; i < count; ++i) { indices[i] = (uint32_t)i; }
        data = [NSData dataWithBytesNoCopy:indices length:count * width freeWhenDone:YES];
    }

    if (type == GLTFPrimitiveTypeLineLoop || type == GLTFPrimitiveTypeLineStrip) {
        data = GLTFLineIndexData(data, count, width, type == GLTFPrimitiveTypeLineLoop);
        type = GLTFPrimitiveTypeLines;
    } else if (type == GLTFPrimitiveTypeTriangleFan) {
        data = GLTFTriangleFanIndexData(data, count, width);
        type = GLTFPrimitiveTypeTriangles;
    }
    *layout = (GLTFIndexLayout){ type, primitiveCount, width };
    return data;
}
