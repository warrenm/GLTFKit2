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
