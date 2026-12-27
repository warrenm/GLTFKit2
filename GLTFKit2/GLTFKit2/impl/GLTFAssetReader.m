
#import "GLTFAssetReader.h"
#import "GLTFMeshoptSupport.h"

#define CGLTF_IMPLEMENTATION
#import "cgltf.h"

static NSString *const GLTFExtensionEXTMeshoptCompression = @"EXT_meshopt_compression";

@interface GLTFUniqueNameGenerator : NSObject
- (NSString *)nextUniqueNameWithPrefix:(NSString *)prefix;
@end

@interface GLTFUniqueNameGenerator ()
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *countsForPrefixes;
@end

@interface GLTFPackageResource : NSObject
@property (nonatomic, strong) GLTFFile *file;
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, strong) NSURL *baseURL;
@property (nonatomic, strong) NSData *data;
@end

@implementation GLTFPackageResource
@end

@interface GLTFAssetReader () {
    cgltf_data *gltf;
}
@property (class, nonatomic, readonly) dispatch_queue_t loaderQueue;
@property (nonatomic, nullable, strong) NSURL *assetURL;
@property (nonatomic, nullable, strong) NSURL *assetDirectoryURL;
@property (nonatomic, nullable, strong) NSString *lastAccessedPath;
@property (nonatomic, weak) GLTFAssetReader *parentReader;
@property (nonatomic, copy) NSDictionary<NSString *, GLTFPackageResource *> *aliases;
@property (nonatomic, strong) NSMutableDictionary<NSUUID *, GLTFPackageResource *> *resources;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSData *> *aliasedBuffers;
@property (nonatomic, strong) NSURL *documentURL;
@property (nonatomic, strong) GLTFFile *embeddedFile;
@property (nonatomic, copy) NSDictionary<GLTFAssetLoadingOption, id> *options;
@property (nonatomic, strong) GLTFAsset *asset;
@property (nonatomic, strong) GLTFUniqueNameGenerator *nameGenerator;
@end

@implementation GLTFUniqueNameGenerator

- (instancetype)init {
    if (self = [super init]) {
        _countsForPrefixes = [NSMutableDictionary dictionary];
    }
    return self;
}

- (NSString *)nextUniqueNameWithPrefix:(NSString *)prefix {
    NSNumber *existingCount = self.countsForPrefixes[prefix];
    if (existingCount != nil) {
        self.countsForPrefixes[prefix] = @(existingCount.integerValue + 1);
        return [NSString stringWithFormat:@"%@%d", prefix, existingCount.intValue + 1];
    }
    self.countsForPrefixes[prefix] = @(1);
    return [NSString stringWithFormat:@"%@%d", prefix, 1];
}

@end

static NSString *_Nullable GLTFUnescapeJSONString(char *str) {
    cgltf_decode_string(str); // This function operates in-place.
    return [NSString stringWithUTF8String:str];
}

static NSString *_Nullable GLTFURLDecodeString(NSString *str) {
    return [str stringByRemovingPercentEncoding];
}

static GLTFComponentType GLTFComponentTypeForType(cgltf_component_type type) {
    return (GLTFComponentType)type;
}

static GLTFValueDimension GLTFDimensionForAccessorType(cgltf_type type) {
    return (GLTFValueDimension)type;
}

static GLTFAlphaMode GLTFAlphaModeFromMode(cgltf_alpha_mode mode) {
    return (GLTFAlphaMode)mode;
}

static GLTFPrimitiveType GLTFPrimitiveTypeFromType(cgltf_primitive_type type) {
    return (GLTFPrimitiveType)type;
}

static GLTFInterpolationMode GLTFInterpolationModeForType(cgltf_interpolation_type type) {
    return (GLTFInterpolationMode)type;
}

static NSString *GLTFTargetPathForPath(cgltf_animation_path_type path) {
    switch (path) {
        case cgltf_animation_path_type_rotation:
            return GLTFAnimationPathRotation;
        case cgltf_animation_path_type_scale:
            return GLTFAnimationPathScale;
        case cgltf_animation_path_type_translation:
            return GLTFAnimationPathTranslation;
        case cgltf_animation_path_type_visible:
            return GLTFAnimationPathVisible;
        case cgltf_animation_path_type_pointer:
            return GLTFAnimationPathPointer;
        case cgltf_animation_path_type_weights:
            return GLTFAnimationPathWeights;
        default:
            return @"";
    }
}

static GLTFLightType GLTFLightTypeForType(cgltf_light_type type) {
    return (GLTFLightType)type;
}

static cgltf_result GLTFReadFile(const struct cgltf_memory_options *memory_options, const struct cgltf_file_options *file_options, const char *path, cgltf_size *size, void **data)
{
    void* (*memory_alloc)(void*, cgltf_size) = memory_options->alloc_func ? memory_options->alloc_func : &cgltf_default_alloc;
    void (*memory_free)(void*, void*) = memory_options->free_func ? memory_options->free_func : &cgltf_default_free;
    GLTFAssetReader *reader = (__bridge GLTFAssetReader *)file_options->user_data;

    NSString *pathString = [NSString stringWithUTF8String:path];
    reader.lastAccessedPath = pathString;
    __block NSURL *fileURL = [NSURL fileURLWithPath:pathString];

    BOOL isAccessingSecurityScoped = [fileURL startAccessingSecurityScopedResource];

    NSInputStream *fileStream = [NSInputStream inputStreamWithURL:fileURL];
    if (!fileStream) {
        return cgltf_result_file_not_found;
    }

    cgltf_size file_size = size ? *size : 0;

    if (file_size == 0) {
        NSNumber *fileSizeValue = nil;
        [fileURL getResourceValue:&fileSizeValue forKey:NSURLFileSizeKey error:nil];

        if (fileSizeValue == nil) {
            return cgltf_result_io_error;
        }

        file_size = fileSizeValue.integerValue;
    }

    uint8_t *file_data = (uint8_t *)memory_alloc(memory_options->user_data, file_size);
    if (!file_data)  {
        return cgltf_result_out_of_memory;
    }

    [fileStream open];
    if (fileStream.streamStatus != NSStreamStatusOpen) {
        memory_free(memory_options->user_data, file_data);
        return cgltf_result_io_error;
    }

    NSInteger read_size = [fileStream read:file_data maxLength:file_size];
    [fileStream close];

    if (read_size != file_size) {
        memory_free(memory_options->user_data, file_data);
        return cgltf_result_io_error;
    }

    if (size) {
        *size = file_size;
    }
    if (data) {
        *data = file_data;
    }

    if (isAccessingSecurityScoped) {
        [fileURL stopAccessingSecurityScopedResource];
    }

    return cgltf_result_success;
}

static cgltf_result GLTFReadFileSecurityScoped(const struct cgltf_memory_options *memory_options, const struct cgltf_file_options *file_options, const char *path, cgltf_size *size, void **data)
{
    GLTFAssetReader *reader = (__bridge GLTFAssetReader *)file_options->user_data;
    void* (*memory_alloc)(void*, cgltf_size) = memory_options->alloc_func ? memory_options->alloc_func : &cgltf_default_alloc;
    void (*memory_free)(void*, void*) = memory_options->free_func ? memory_options->free_func : &cgltf_default_free;

    if (reader.assetDirectoryURL == nil) {
        NSLog(@"Security-scoped access for asset directory was requested but no directory URL was provided. Falling back to ordinary file reading path...");
        return GLTFReadFile(memory_options, file_options, path, size, data);
    }

    NSString *pathString = [NSString stringWithUTF8String:path];
    reader.lastAccessedPath = pathString;

    NSURL *directoryURL = reader.assetDirectoryURL;
    BOOL isAccessingDirectorySecurityScoped = [directoryURL startAccessingSecurityScopedResource];

    __block cgltf_size file_size = size ? *size : 0;
    __block NSInteger read_size = 0;
    __block uint8_t *file_data = NULL;
    __block cgltf_result result = cgltf_result_file_not_found;

    NSURL *fileURL = nil;
    if ([pathString hasPrefix:directoryURL.path]) {
        NSString *pathSuffix = [pathString substringFromIndex:[[pathString commonPrefixWithString:directoryURL.path options:0] length] + 1];
        fileURL = [directoryURL URLByAppendingPathComponent:pathSuffix];
    }

    NSError *coordinationError = nil;
    NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] init];
    [coordinator coordinateReadingItemAtURL:fileURL options:0 error:&coordinationError byAccessor:^(NSURL *newURL) {
        NSInputStream *fileStream = [NSInputStream inputStreamWithURL:newURL];
        if (!fileStream) {
            result = cgltf_result_file_not_found; return;
        }

        if (file_size == 0) {
            NSNumber *fileSizeValue = nil;
            [newURL getResourceValue:&fileSizeValue forKey:NSURLFileSizeKey error:nil];

            if (fileSizeValue == nil) {
                result = cgltf_result_io_error;
            }

            file_size = fileSizeValue.integerValue;
        }

        file_data = (uint8_t *)memory_alloc(memory_options->user_data, file_size);
        if (!file_data)  {
            result = cgltf_result_out_of_memory; return;
        }

        [fileStream open];
        if (fileStream.streamStatus != NSStreamStatusOpen) {
            result = cgltf_result_io_error; return;
        }

        read_size = [fileStream read:file_data maxLength:file_size];
        [fileStream close];
    }];

    if (isAccessingDirectorySecurityScoped) {
        [directoryURL stopAccessingSecurityScopedResource];
        isAccessingDirectorySecurityScoped = NO;
    }

    if (read_size != file_size) {
        memory_free(memory_options->user_data, file_data);
        return cgltf_result_io_error;
    }

    if (size) {
        *size = file_size;
    }
    if (data) {
        *data = file_data;
    }

    return cgltf_result_success;
}

static NSError *GLTFErrorForCGLTFStatus(cgltf_result result, NSString *_Nullable failedFilePath) {
    NSString *description = @"";
    switch (result) {
        case cgltf_result_success:
            description = @"The operation succeeded.";
            break;
        case cgltf_result_data_too_short:
            description = @"Data was too short.";
            break;
        case cgltf_result_unknown_format:
            description = @"The asset is in an unknown format.";
            break;
        case cgltf_result_invalid_json:
            description = @"The asset contains invalid JSON data.";
            break;
        case cgltf_result_invalid_gltf:
            description = @"The asset is not a valid glTF asset.";
            break;
        case cgltf_result_invalid_options:
            description = @"Invalid options were provided to the glTF parser.";
            break;
        case cgltf_result_file_not_found:
            description = [NSString stringWithFormat:@"The file at %@ could not be found",
                           failedFilePath ?: @"the provided path"];
            break;
        case cgltf_result_io_error:
            description = @"An I/O error occurred.";
            break;
        case cgltf_result_out_of_memory:
            description = @"The system is out of memory.";
            break;
        case cgltf_result_unsupported_version:
            return [NSError errorWithDomain:GLTFErrorDomain code:GLTFErrorCodeUnsupportedVersion userInfo:@{
                NSLocalizedDescriptionKey : @"The asset requires an unsupported glTF version."
            }];
        case cgltf_result_legacy_gltf:
            description = @"The asset is in an unsupported (legacy) glTF format.";
            break;
        default:
            description = @"An unknown error occurred.";
            break;
    }

    return [NSError errorWithDomain:GLTFErrorDomain code:(result + 1000) userInfo:@{
        NSLocalizedDescriptionKey : description
    }];
}

_Nullable id GLTFObjectFromExtras(char const* json, cgltf_extras extras, NSError **outError) {
    size_t length = extras.end_offset - extras.start_offset;
    if (length == 0) {
        return nil;
    }
    NSError *internalError = nil;
    NSData *jsonData = [NSData dataWithBytesNoCopy:(void *)(json + extras.start_offset)
                                            length:length
                                      freeWhenDone:NO];
    id obj = [NSJSONSerialization JSONObjectWithData:jsonData
                                             options:NSJSONReadingFragmentsAllowed
                                               error:&internalError];
    if (outError && internalError) {
        *outError = internalError;
    }
    return obj;
}

NSDictionary *GLTFConvertExtensions(cgltf_extension *extensions, size_t count, NSError **outError) {
    NSMutableDictionary *extensionsMap = [NSMutableDictionary dictionary];
    NSError *internalError = nil;
    for (int i = 0; i < count; ++i) {
        cgltf_extension *extension = extensions + i;
        if (extension->name == NULL || extension->data == NULL) {
            continue;
        }
        NSString *name = [NSString stringWithUTF8String:extension->name];
        NSData *jsonData = [NSData dataWithBytesNoCopy:extension->data length:strlen(extension->data) freeWhenDone:NO];
        id obj = [NSJSONSerialization JSONObjectWithData:jsonData
                                                 options:NSJSONReadingFragmentsAllowed
                                                   error:&internalError];
        if (obj) {
            extensionsMap[name] = obj;
        } else if (internalError != nil) {
            if (outError) {
                *outError = internalError;
            }
            break;
        }
    }
    if (outError && internalError) {
        *outError = internalError;
    }
    return extensionsMap;
}

@implementation GLTFAssetReader

+ (GLTFAsset *)sceneResourcesForAsset:(GLTFAsset *)asset {
    if (!asset.externalAssets.count) {
        return asset;
    }
    NSMutableArray<GLTFAsset *> *documents = [NSMutableArray arrayWithObject:asset];
    for (NSUInteger i = 0; i < documents.count; ++i) {
        for (GLTFNode *node in documents[i].nodes) {
            if (node.externalAssetInstance.defaultScene) [documents addObject:node.externalAssetInstance];
        }
    }
    if (documents.count == 1) {
        return asset;
    }
    GLTFAsset *resources = [GLTFAsset new];
    resources.scenes = asset.scenes;
    resources.defaultScene = asset.defaultScene;
    resources.images = [documents valueForKeyPath:@"@unionOfArrays.images"];
    resources.samplers = [documents valueForKeyPath:@"@unionOfArrays.samplers"];
    resources.textures = [documents valueForKeyPath:@"@unionOfArrays.textures"];
    resources.materials = [documents valueForKeyPath:@"@unionOfArrays.materials"];
    resources.meshes = [documents valueForKeyPath:@"@unionOfArrays.meshes"];
    resources.cameras = [documents valueForKeyPath:@"@unionOfArrays.cameras"];
    resources.lights = [documents valueForKeyPath:@"@unionOfArrays.lights"];
    resources.nodes = [documents valueForKeyPath:@"@unionOfArrays.nodes"];
    resources.animations = [documents valueForKeyPath:@"@unionOfArrays.animations"];
    return resources;
}

+ (dispatch_queue_t)loaderQueue {
    static dispatch_once_t onceToken;
    static dispatch_queue_t _loaderQueue;
    dispatch_once(&onceToken, ^{
        _loaderQueue = dispatch_queue_create("com.metalbyexample.gltfkit2.asset-loader", DISPATCH_QUEUE_CONCURRENT);
    });
    return _loaderQueue;
}

+ (void)loadAssetWithURL:(NSURL *)url
                 options:(NSDictionary<GLTFAssetLoadingOption, id> *)options
                 handler:(nullable GLTFAssetLoadingHandler)handler
{
    dispatch_async(self.loaderQueue, ^{
        GLTFAssetReader *loader = [GLTFAssetReader new];
        [loader syncLoadAssetWithURL:url data:nil options:options handler:handler];
    });
}

+ (void)loadAssetWithData:(NSData *)data
                  options:(NSDictionary<GLTFAssetLoadingOption, id> *)options
                  handler:(nullable GLTFAssetLoadingHandler)handler
{
    dispatch_async(self.loaderQueue, ^{
        GLTFAssetReader *loader = [GLTFAssetReader new];
        [loader syncLoadAssetWithURL:nil data:data options:options handler:handler];
    });
}

+ (GLTFAsset *)loadAssetWithURL:(NSURL *)url
                        options:(NSDictionary<GLTFAssetLoadingOption, id> *)options
                          error:(NSError **)error
{
    __block GLTFAsset *asset = nil;
    __block NSError *internalError = nil;
    GLTFAssetReader *loader = [GLTFAssetReader new];
    [loader syncLoadAssetWithURL:url data:nil options:options handler:^(float progress,
                                                                        GLTFAssetStatus status,
                                                                        GLTFAsset *maybeAsset,
                                                                        NSError *maybeError,
                                                                        BOOL *stop)
    {
        asset = maybeAsset;
        internalError = maybeError;
    }];
    if (internalError != nil) {
        if (error != nil) {
            *error = internalError;
        }
        return nil;
    }
    return asset;
}

+ (GLTFAsset *)loadAssetWithData:(NSData *)data
                         options:(NSDictionary<GLTFAssetLoadingOption, id> *)options
                           error:(NSError **)error
{
    __block GLTFAsset *asset = nil;
    __block NSError *internalError = nil;
    GLTFAssetReader *loader = [GLTFAssetReader new];
    [loader syncLoadAssetWithURL:nil data:data options:options handler:^(float progress,
                                                                         GLTFAssetStatus status,
                                                                         GLTFAsset *maybeAsset,
                                                                         NSError *maybeError,
                                                                         BOOL *stop)
    {
        asset = maybeAsset;
        internalError = maybeError;
    }];
    if (internalError != nil) {
        if (error != nil) {
            *error = internalError;
        }
        return nil;
    }
    return asset;
}

- (instancetype)init {
    if (self = [super init]) {
        _nameGenerator = [GLTFUniqueNameGenerator new];
    }
    return self;
}

- (void)syncLoadAssetWithURL:(nullable NSURL *)assetURL
                        data:(nullable NSData *)data
                     options:(NSDictionary<GLTFAssetLoadingOption, id> *)options
                     handler:(nullable GLTFAssetLoadingHandler)handler
{
    self.options = options;
    self.assetURL = assetURL;
    self.assetDirectoryURL = options[GLTFAssetAssetDirectoryURLKey];

    if (assetURL) {
        self.lastAccessedPath = assetURL.path;
    }

    BOOL stop = NO;
    if (assetURL == nil && data == nil) {
        if (handler) {
            NSError *error = [NSError errorWithDomain:GLTFErrorDomain
                                                 code:GLTFErrorCodeNoDataToLoad
                                             userInfo:
                              @{ NSLocalizedDescriptionKey : @"URL and data cannot both be nil when loading asset" }];
            handler(1.0, GLTFAssetStatusError, nil, error, &stop);
        }
        return;
    }

    @try {
        NSError *internalError = nil;
        NSData *internalData = [data copy] ?: [NSData dataWithContentsOfURL:assetURL
                                                                    options:NSDataReadingMappedIfSafe
                                                                      error:&internalError];
        if (internalData == nil) {
            NSMutableDictionary *userInfo = [@{ NSLocalizedDescriptionKey : @"Failed to open file" } mutableCopy];
            if (internalError) {
                userInfo[NSUnderlyingErrorKey] = internalError;
            }
            NSError *error = [NSError errorWithDomain:GLTFErrorDomain code:GLTFErrorCodeFailedToLoad userInfo:userInfo];
            handler(1.0, GLTFAssetStatusError, nil, error, &stop);
            return;
        }

        if (!self.embeddedFile && assetURL.isFileURL) {
            self.documentURL = [NSURL fileURLWithPath:assetURL.path].URLByStandardizingPath.URLByResolvingSymlinksInPath;
        }
        for (GLTFAssetReader *ancestor = self.parentReader; ancestor; ancestor = ancestor.parentReader) {
            if ([self.documentURL isEqual:ancestor.documentURL] ||
                (self.embeddedFile && self.embeddedFile == ancestor.embeddedFile)) {
                handler(1.0, GLTFAssetStatusError, nil, GLTFErrorForCGLTFStatus(cgltf_result_invalid_gltf, nil), &stop);
                return;
            }
        }

        cgltf_options parseOptions = {0};
        parseOptions.file.read = self.assetDirectoryURL ? GLTFReadFileSecurityScoped : GLTFReadFile;
        parseOptions.file.user_data = (__bridge void *)self;
        cgltf_result result = cgltf_parse(&parseOptions, internalData.bytes, internalData.length, &gltf);
        if (result == cgltf_result_success) {
            result = cgltf_validate_promotions(gltf);
        }

        if (result != cgltf_result_success) {
            NSError *error = GLTFErrorForCGLTFStatus(result, self.lastAccessedPath);
            handler(1.0, GLTFAssetStatusError, nil, error, &stop);
        } else {
            NSError *aliasError = nil;
            if (![self resolveBufferAliases:&aliasError]) {
                handler(1.0, GLTFAssetStatusError, nil, aliasError, &stop);
                return;
            }
            result = cgltf_load_buffers(&parseOptions, gltf, assetURL.fileSystemRepresentation);
            if (result != cgltf_result_success) {
                NSError *error = GLTFErrorForCGLTFStatus(result, self.lastAccessedPath);
                handler(1.0, GLTFAssetStatusError, nil, error, &stop);
            } else {
                NSError *error = nil;
                [self convertAsset:&error source:internalData];
                if (error == nil) {
                    handler(1.0, GLTFAssetStatusComplete, self.asset, nil, &stop);
                } else {
                    handler(1.0, GLTFAssetStatusError, nil, error, &stop);
                }
            }
        }
    }
    @catch (NSException *exception) {
        NSString *description = [NSString stringWithFormat:@"An exception occurred when loading (%@)", exception.reason];
        NSError *exceptionError = [NSError errorWithDomain:GLTFErrorDomain
                                                      code:GLTFErrorCodeFailedToLoad
                                                  userInfo:@{ NSLocalizedDescriptionKey : description }];
        handler(1.0, GLTFAssetStatusError, nil, exceptionError, &stop);
    }
    @finally {
        cgltf_free(gltf);
    }
}

- (void)convertFileReferences {
    NSMutableArray<GLTFFile *> *files = [NSMutableArray arrayWithCapacity:gltf->files_count];
    for (cgltf_size i = 0; i < gltf->files_count; ++i) {
        cgltf_file *f = &gltf->files[i];
        GLTFFile *file = [GLTFFile new];
        if (f->name) file.name = GLTFUnescapeJSONString(f->name);
        file.mimeType = [NSString stringWithUTF8String:f->mime_type];
        if (f->uri) file.uri = [NSString stringWithUTF8String:f->uri];
        if (f->buffer_view) file.bufferView = self.asset.bufferViews[f->buffer_view - gltf->buffer_views];
        file.extensions = GLTFConvertExtensions(f->extensions, f->extensions_count, nil);
        file.extras = GLTFObjectFromExtras(gltf->json, f->extras, nil);
        [files addObject:file];
    }
    // Alias targets can appear later in the file table.
    for (cgltf_size i = 0; i < gltf->files_count; ++i) {
        cgltf_file *f = &gltf->files[i];
        NSMutableArray *aliases = [NSMutableArray arrayWithCapacity:f->aliases_count];
        for (cgltf_size j = 0; j < f->aliases_count; ++j) {
            cgltf_file_alias *a = &f->aliases[j];
            GLTFFileAlias *alias = [GLTFFileAlias new];
            alias.alias = [NSString stringWithUTF8String:a->alias];
            alias.file = files[a->file - gltf->files];
            alias.extensions = GLTFConvertExtensions(a->extensions, a->extensions_count, nil);
            alias.extras = GLTFObjectFromExtras(gltf->json, a->extras, nil);
            [aliases addObject:alias];
        }
        files[i].aliases = aliases;
    }
    self.asset.files = files;
    if (files.count) self.resources = [NSMutableDictionary dictionaryWithCapacity:files.count];
    for (GLTFFile *file in files) {
        GLTFPackageResource *resource = [self aliasForURI:file.uri];
        if (!resource) {
            resource = [GLTFPackageResource new];
            resource.file = file;
            if (file.uri) resource.url = [NSURL URLWithString:file.uri relativeToURL:self.assetURL].absoluteURL;
            BOOL embedded = file.bufferView || [resource.url.scheme isEqualToString:@"data"];
            resource.baseURL = embedded ? self.assetURL : resource.url;
        }
        self.resources[file.identifier] = resource;
    }
    NSMutableArray *assets = [NSMutableArray arrayWithCapacity:gltf->external_assets_count];
    for (cgltf_size i = 0; i < gltf->external_assets_count; ++i) {
        cgltf_external_asset *a = &gltf->external_assets[i];
        GLTFExternalAsset *external = [GLTFExternalAsset new];
        external.file = files[a->file - gltf->files];
        if (a->name) external.name = GLTFUnescapeJSONString(a->name);
        external.extensions = GLTFConvertExtensions(a->extensions, a->extensions_count, nil);
        external.extras = GLTFObjectFromExtras(gltf->json, a->extras, nil);
        [assets addObject:external];
    }
    self.asset.externalAssets = assets;
}

- (GLTFPackageResource *)aliasForURI:(NSString *)uri {
    if (!uri || [uri hasPrefix:@"data:"]) return nil;
    return self.aliases[uri];
}

- (NSData *)readResource:(GLTFPackageResource *)resource error:(NSError **)error {
    if (resource.data) return resource.data;
    GLTFBufferView *view = resource.file.bufferView;
    NSURL *url = resource.url;
    if (view) {
        NSData *storage = view.buffer.data;
        if (!storage || view.offset > storage.length || view.length > storage.length - view.offset) {
            *error = GLTFErrorForCGLTFStatus(cgltf_result_data_too_short, nil);
            return nil;
        }
        resource.data = [[NSData alloc] initWithBytesNoCopy:(uint8_t *)storage.bytes + view.offset
                                                    length:view.length
                                               deallocator:^(void *bytes, NSUInteger length) {
            (void)storage;
        }];
        return resource.data;
    }
    if (!url.isFileURL && ![url.scheme isEqualToString:@"data"]) {
        *error = GLTFErrorForCGLTFStatus(cgltf_result_file_not_found, resource.file.uri);
        return nil;
    }
    BOOL scoped = [self.assetDirectoryURL startAccessingSecurityScopedResource];
    @try {
        resource.data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:error];
        return resource.data;
    } @finally {
        if (scoped) [self.assetDirectoryURL stopAccessingSecurityScopedResource];
    }
}

- (BOOL)resolveBufferAliases:(NSError **)error {
    if (!self.aliases.count) return YES;
    self.aliasedBuffers = [NSMutableDictionary dictionary];
    for (cgltf_size i = 0; i < gltf->buffers_count; ++i) {
        cgltf_buffer *buffer = &gltf->buffers[i];
        if (!buffer->uri) continue;
        GLTFPackageResource *target = [self aliasForURI:[NSString stringWithUTF8String:buffer->uri]];
        if (!target) continue;
        NSData *bytes = [self readResource:target error:error];
        if (!bytes) return NO;
        if (bytes.length < buffer->size) {
            *error = GLTFErrorForCGLTFStatus(cgltf_result_data_too_short, target.file.uri);
            return NO;
        }
        if (bytes.length > buffer->size) bytes = [bytes subdataWithRange:NSMakeRange(0, buffer->size)];
        self.aliasedBuffers[@(i)] = bytes;
        buffer->data = (void *)bytes.bytes;
        buffer->data_free_method = cgltf_data_free_method_none;
    }
    return YES;
}

- (BOOL)instantiateExternalAssets:(NSError **)error {
    for (GLTFNode *node in self.asset.nodes) {
        GLTFFile *file = node.externalAsset.file;
        if (!file) continue;
        GLTFPackageResource *resource = self.resources[file.identifier];
        NSData *bytes = [self readResource:resource error:error];
        if (!bytes) return NO;
        GLTFAssetReader *child = [GLTFAssetReader new];
        child.parentReader = self;
        NSMutableDictionary *aliases = [NSMutableDictionary dictionary];
        // Aliases are local to the instantiated document, even when its bytes were redirected.
        for (GLTFFileAlias *alias in file.aliases) aliases[alias.alias] = self.resources[alias.file.identifier];
        child.aliases = aliases;
        if (resource.file.bufferView || [resource.url.scheme isEqualToString:@"data"]) child.embeddedFile = resource.file;
        __block NSError *failure = nil;
        [child syncLoadAssetWithURL:resource.baseURL data:bytes options:self.options handler:^(float progress, GLTFAssetStatus status,
                GLTFAsset *instance, NSError *loadError, BOOL *stop) {
            failure = loadError;
            node.externalAssetInstance = instance;
        }];
        if (!node.externalAssetInstance) {
            *error = failure;
            return NO;
        }
        NSArray *roots = node.externalAssetInstance.defaultScene.nodes;
        if (roots.count) node.childNodes = [node.childNodes arrayByAddingObjectsFromArray:roots];
    }
    return YES;
}

- (NSArray *)convertBuffers:(NSData *)source {
    NSMutableArray *buffers = [NSMutableArray arrayWithCapacity:gltf->buffers_count];
    for (int i = 0; i < gltf->buffers_count; ++i) {
        cgltf_buffer *b = gltf->buffers + i;
        GLTFBuffer *buffer = nil;
        NSData *aliased = self.aliasedBuffers[@(i)];
        if (aliased) {
            buffer = [[GLTFBuffer alloc] initWithData:aliased];
        } else if (b->data && gltf->glb_version && b->data_free_method == cgltf_data_free_method_none) {
            // Keep the container alive for as long as any slice of its mapped bytes is in use.
            NSData *slice = [[NSData alloc] initWithBytesNoCopy:b->data length:b->size deallocator:^(void *bytes, NSUInteger length) {
                (void)source;
            }];
            buffer = [[GLTFBuffer alloc] initWithData:slice];
        } else if (b->data) {
            buffer = [[GLTFBuffer alloc] initWithData:[NSData dataWithBytes:b->data length:b->size]];
        } else {
            buffer = [[GLTFBuffer alloc] initWithLength:b->size];
        }
        if (b->has_chunk) buffer.chunkIndex = @(b->chunk);
        buffer.name = b->name ? GLTFUnescapeJSONString(b->name)
                              : [self.nameGenerator nextUniqueNameWithPrefix:@"Buffer"];
        buffer.extensions = GLTFConvertExtensions(b->extensions, b->extensions_count, nil);
        NSDictionary *meshoptExtension = buffer.extensions[GLTFExtensionEXTMeshoptCompression];
        if (meshoptExtension) {
            BOOL isFallback = [meshoptExtension[@"fallback"] boolValue];
            buffer.meshoptFallback = isFallback;
        }
        buffer.extras = GLTFObjectFromExtras(gltf->json, b->extras, nil);
        [buffers addObject:buffer];
    }
    return buffers;
}

- (NSArray *)convertBufferViews {
    NSMutableArray *bufferViews = [NSMutableArray arrayWithCapacity:gltf->buffer_views_count];

    // If we have meshopt-encoded buffer views, we need somewhere to write their decoded data.
    // If the buffer referenced by a buffer view is tagged as a fallback, it shouldn't have
    // a URI and we shouldn't have allocated any storage to it. Now that we are loading buffer
    // views, we allocate mutable storage for each fallback buffer so that we can write into
    // them during meshopt decompression. The extension spec requires that the buffer referenced
    // by a buffer view has a byte length large enough to hold any buffer views that reference it.
    // If a fallback buffer has pre-existing data (an unusual configuration), we ignore its contents
    // and create ad-hoc buffers for each meshopt-compressed buffer view.
    NSMutableDictionary *mutableDatasForBuffers = [NSMutableDictionary dictionary];
    for (GLTFBuffer *buffer in self.asset.buffers) {
        if (buffer.isMeshoptFallback && (buffer.data == nil)) {
            mutableDatasForBuffers[buffer.identifier] = [NSMutableData dataWithLength:buffer.length];
        }
    }

    for (int i = 0; i < gltf->buffer_views_count; ++i) {
        cgltf_buffer_view *bv = gltf->buffer_views + i;
        size_t bufferIndex = cgltf_buffer_index(gltf, bv->buffer);
        GLTFBufferView *bufferView = [[GLTFBufferView alloc] initWithBuffer:self.asset.buffers[bufferIndex]
                                                                     length:bv->size
                                                                     offset:bv->offset
                                                                     stride:bv->stride];
        bufferView.name = bv->name ? GLTFUnescapeJSONString(bv->name)
                                   : [self.nameGenerator nextUniqueNameWithPrefix:@"BufferView"];
        bufferView.extensions = GLTFConvertExtensions(bv->extensions, bv->extensions_count, nil);
        bufferView.extras = GLTFObjectFromExtras(gltf->json, bv->extras, nil);

        if (bv->has_meshopt_compression) {
            cgltf_meshopt_compression *mo = &bv->meshopt_compression;
            size_t sourceBufferIndex = cgltf_buffer_index(gltf, mo->buffer);
            GLTFBuffer *sourceBuffer = self.asset.buffers[sourceBufferIndex];
            GLTFMeshoptCompression *meshopt = [[GLTFMeshoptCompression alloc] initWithBuffer:sourceBuffer
                                                                                      length:mo->size
                                                                                      stride:mo->stride
                                                                                       count:mo->count
                                                                                        mode:(GLTFMeshoptCompressionMode)mo->mode];
            meshopt.offset = mo->offset;
            meshopt.filter = (GLTFMeshoptCompressionFilter)mo->filter;
            bufferView.meshoptCompression = meshopt;

            NSError *error = nil;
            NSMutableData *targetBufferData = mutableDatasForBuffers[bufferView.buffer.identifier];
            if (targetBufferData) {
                uint8_t *targetBufferViewPtr = targetBufferData.mutableBytes + bufferView.offset;
                GLTFMeshoptDecodeBufferView(bufferView, targetBufferViewPtr, &error);
            } else {
                // We don't have a fallback buffer, so we have nowhere to write our decoded data, so allocate some.
                targetBufferData = [NSMutableData dataWithLength:bufferView.length];
                GLTFMeshoptDecodeBufferView(bufferView, targetBufferData.mutableBytes, &error);

                // Create a new ad-hoc buffer to wrap the buffer view's decompressed storage and patch the buffer view
                GLTFBuffer *adhocBuffer = [[GLTFBuffer alloc] initWithData:targetBufferData];
                adhocBuffer.meshoptFallback = YES;
                bufferView.buffer = adhocBuffer;
                bufferView.offset = 0;

                self.asset.buffers = [self.asset.buffers arrayByAddingObject:adhocBuffer];
            }
        }

        [bufferViews addObject:bufferView];
    }

    // Write back any storage that was allocated to a fallback buffer now that it's
    // been populated by its referencing meshopt-compressed buffer views
    for (GLTFBuffer *buffer in self.asset.buffers) {
        if (buffer.isMeshoptFallback && buffer.data == nil) {
            buffer.data = mutableDatasForBuffers[buffer.identifier];
        }
    }

    return bufferViews;
}

static NSArray<NSNumber *> *GLTFConvertAccessorBounds(const cgltf_accessor *accessor, const cgltf_accessor_bounds *bounds) {
    cgltf_size count = cgltf_num_components(accessor->type);
    cgltf_bound_type type = cgltf_accessor_bound_type(accessor->component_type);
    NSMutableArray *values = [NSMutableArray arrayWithCapacity:count];
    for (cgltf_size i = 0; i < count; ++i) {
        switch (type) {
            case cgltf_bound_type_signed:
                [values addObject:@(bounds->signed_values[i])];
                break;
            case cgltf_bound_type_unsigned:
                [values addObject:@(bounds->unsigned_values[i])];
                break;
            case cgltf_bound_type_float:
                [values addObject:@(bounds->float_values[i])];
                break;
        }
    }
    return values;
}

- (NSArray *)convertAccessors
{
    NSMutableArray *accessors = [NSMutableArray arrayWithCapacity:gltf->accessors_count];
    for (int i = 0; i < gltf->accessors_count; ++i) {
        cgltf_accessor *a = gltf->accessors + i;
        GLTFBufferView *bufferView = nil;
        if (a->buffer_view) {
            size_t bufferViewIndex = cgltf_buffer_view_index(gltf, a->buffer_view);
            bufferView = self.asset.bufferViews[bufferViewIndex];
        }
        GLTFAccessor *accessor = [[GLTFAccessor alloc] initWithBufferView:bufferView
                                                                   offset:a->offset
                                                            componentType:GLTFComponentTypeForType(a->component_type)
                                                                dimension:GLTFDimensionForAccessorType(a->type)
                                                                    count:a->count
                                                               normalized:a->normalized];

        if (a->has_min) accessor.minValues = GLTFConvertAccessorBounds(a, &a->min);
        if (a->has_max) accessor.maxValues = GLTFConvertAccessorBounds(a, &a->max);
        if (a->is_sparse) {
            GLTFBufferView *valuesBufferView = nil;
            if (a->sparse.values_buffer_view) {
                size_t valuesBufferViewIndex = cgltf_buffer_view_index(gltf, a->sparse.values_buffer_view);
                valuesBufferView = self.asset.bufferViews[valuesBufferViewIndex];
            }
            GLTFBufferView *indicesBufferView = nil;
            if (a->sparse.indices_buffer_view) {
                size_t indicesBufferViewIndex = cgltf_buffer_view_index(gltf, a->sparse.indices_buffer_view);
                indicesBufferView = self.asset.bufferViews[indicesBufferViewIndex];
            }

            if (valuesBufferView) {
                GLTFSparseStorage *sparse = [[GLTFSparseStorage alloc] initWithValues:valuesBufferView
                                                                          valueOffset:a->sparse.values_byte_offset
                                                                              indices:indicesBufferView
                                                                          indexOffset:a->sparse.indices_byte_offset
                                                                   indexComponentType:GLTFComponentTypeForType(a->sparse.indices_component_type)
                                                                                count:a->sparse.count];
                accessor.sparse = sparse;
            }
        }

        accessor.name = a->name ? GLTFUnescapeJSONString(a->name)
                                : [self.nameGenerator nextUniqueNameWithPrefix:@"Accessor"];
        accessor.extensions = GLTFConvertExtensions(a->extensions, a->extensions_count, nil);
        accessor.extras = GLTFObjectFromExtras(gltf->json, a->extras, nil);
        [accessors addObject:accessor];
    }
    return accessors;
}

- (NSArray *)convertTextureSamplers
{
    NSMutableArray *textureSamplers = [NSMutableArray arrayWithCapacity:gltf->samplers_count];
    for (int i = 0; i < gltf->samplers_count; ++i) {
        cgltf_sampler *s = gltf->samplers + i;
        GLTFTextureSampler *sampler = [GLTFTextureSampler new];
        sampler.magFilter = (GLTFMagFilter)s->mag_filter;
        sampler.minMipFilter = (GLTFMinMipFilter)s->min_filter;
        sampler.wrapS = (GLTFAddressMode)s->wrap_s;
        sampler.wrapT = (GLTFAddressMode)s->wrap_t;
        sampler.name = s->name ? GLTFUnescapeJSONString(s->name)
                               : [self.nameGenerator nextUniqueNameWithPrefix:@"Sampler"];
        sampler.extensions = GLTFConvertExtensions(s->extensions, s->extensions_count, nil);
        sampler.extras = GLTFObjectFromExtras(gltf->json, s->extras, nil);
        [textureSamplers addObject:sampler];
    }
    return textureSamplers;
}

- (NSArray *)convertImages
{
    NSMutableArray *images = [NSMutableArray arrayWithCapacity:gltf->images_count];
    for (int i = 0; i < gltf->images_count; ++i) {
        cgltf_image *img = gltf->images + i;
        GLTFImage *image = nil;
        if (img->buffer_view) {
            size_t bufferViewIndex = cgltf_buffer_view_index(gltf, img->buffer_view);
            GLTFBufferView *bufferView = self.asset.bufferViews[bufferViewIndex];
            NSString *mime = [NSString stringWithUTF8String:img->mime_type ? img->mime_type : "image/image"];
            image = [[GLTFImage alloc] initWithBufferView:bufferView mimeType:mime];
        } else {
            assert(img->uri);
            NSString *uri = [NSString stringWithUTF8String:img->uri];
            GLTFPackageResource *target = [self aliasForURI:uri];
            if (target) {
                if (target.file.bufferView) {
                    image = [[GLTFImage alloc] initWithBufferView:target.file.bufferView mimeType:target.file.mimeType];
                } else {
                    image = [[GLTFImage alloc] initWithURI:target.url];
                }
            } else if ([uri hasPrefix:@"data:"]) {
                image = [[GLTFImage alloc] initWithURI:[NSURL URLWithString:uri]];
            } else {
                NSURL *baseURI = [self.asset.url URLByDeletingLastPathComponent];
                NSURL *imageURI = [baseURI URLByAppendingPathComponent:GLTFURLDecodeString(uri)];
                image = [[GLTFImage alloc] initWithURI:imageURI];
            }
        }
        image.name = img->name ? GLTFUnescapeJSONString(img->name)
                               : [self.nameGenerator nextUniqueNameWithPrefix:@"Image"];
        image.extensions = GLTFConvertExtensions(img->extensions, img->extensions_count, nil);
        image.extras = GLTFObjectFromExtras(gltf->json, img->extras, nil);

        // Setting this allows us to perform security-scoped access later on when lazily loading textures.
        image.assetDirectoryURL = self.assetDirectoryURL;

        [images addObject:image];
    }
    return images;
}

- (NSArray *)convertTextures
{
    NSMutableArray *textures = [NSMutableArray arrayWithCapacity:gltf->textures_count];
    for (int i = 0; i < gltf->textures_count; ++i) {
        cgltf_texture *t = gltf->textures + i;
        GLTFImage *image = nil, *basisUImage = nil, *webpImage = nil;
        GLTFTextureSampler *sampler = nil;
        if (t->image) {
            size_t imageIndex = cgltf_image_index(gltf, t->image);
            image = self.asset.images[imageIndex];
        }
        if (t->has_basisu) {
            size_t imageIndex = cgltf_image_index(gltf, t->basisu_image);
            basisUImage = self.asset.images[imageIndex];
        }
        if (t->has_webp) {
            size_t imageIndex = cgltf_image_index(gltf, t->webp_image);
            webpImage = self.asset.images[imageIndex];
        }
        if (t->sampler) {
            size_t samplerIndex = cgltf_sampler_index(gltf, t->sampler);
            sampler = self.asset.samplers[samplerIndex];
        }
        GLTFTexture *texture = [[GLTFTexture alloc] initWithSource:image basisUSource:basisUImage];
        if (webpImage) {
            texture.webpSource = webpImage;
        }
        texture.sampler = sampler;
        texture.name = t->name ? GLTFUnescapeJSONString(t->name)
                               : [self.nameGenerator nextUniqueNameWithPrefix:@"Texture"];
        texture.extensions = GLTFConvertExtensions(t->extensions, t->extensions_count, nil);
        texture.extras = GLTFObjectFromExtras(gltf->json, t->extras, nil);
        [textures addObject:texture];
    }
    return textures;
}

- (GLTFTextureParams *)textureParamsFromTextureView:(cgltf_texture_view *)tv {
    size_t textureIndex = cgltf_texture_index(gltf, tv->texture);
    GLTFTextureParams *params = [GLTFTextureParams new];
    params.texture = self.asset.textures[textureIndex];
    params.scale = tv->scale;
    params.texCoord = tv->texcoord;
    if (tv->has_transform) {
        GLTFTextureTransform *transform = [GLTFTextureTransform new];
        transform.offset = (simd_float2){ tv->transform.offset[0], tv->transform.offset[1] };
        transform.rotation = tv->transform.rotation;
        transform.scale = (simd_float2){ tv->transform.scale[0], tv->transform.scale[1] };
        if (tv->transform.has_texcoord) {
            transform.hasTexCoord = YES;
            transform.texCoord = tv->transform.texcoord;
        }
        params.transform = transform;
    }
    return params;
}

- (NSArray *)convertMaterials
{
    NSMutableArray *materials = [NSMutableArray arrayWithCapacity:gltf->materials_count];
    for (int i = 0; i < gltf->materials_count; ++i) {
        cgltf_material *m = gltf->materials + i;
        GLTFMaterial *material = [GLTFMaterial new];
        if (m->normal_texture.texture) {
            material.normalTexture = [self textureParamsFromTextureView:&m->normal_texture];
        }
        if (m->occlusion_texture.texture) {
            material.occlusionTexture = [self textureParamsFromTextureView:&m->occlusion_texture];
        }
        material.emissive = [GLTFEmissiveParams new];
        float *emissive = m->emissive_factor;
        material.emissive.emissiveFactor = (simd_float3){ emissive[0], emissive[1], emissive[2] };
        if (m->emissive_texture.texture) {
            material.emissive.emissiveTexture = [self textureParamsFromTextureView:&m->emissive_texture];
        }
        if (m->has_emissive_strength) {
            material.emissive.emissiveStrength = m->emissive_strength.emissive_strength;
        } else if (m->has_core_emissive_strength) {
            material.emissive.emissiveStrength = m->core_emissive_strength;
        }
        material.alphaMode = GLTFAlphaModeFromMode(m->alpha_mode);
        material.alphaCutoff = m->alpha_cutoff;
        material.doubleSided = (BOOL)m->double_sided;
        if (m->has_ior) {
            material.indexOfRefraction = @(m->ior.ior);
        }
        if (m->has_dispersion) {
            material.dispersion = @(m->dispersion.dispersion);
        }
        if (m->has_pbr_metallic_roughness) {
            GLTFPBRMetallicRoughnessParams *pbr = [GLTFPBRMetallicRoughnessParams new];
            float *baseColor = m->pbr_metallic_roughness.base_color_factor;
            pbr.baseColorFactor = (simd_float4){ baseColor[0], baseColor[1], baseColor[2], baseColor[3] };
            if (m->pbr_metallic_roughness.base_color_texture.texture) {
                pbr.baseColorTexture = [self textureParamsFromTextureView:&m->pbr_metallic_roughness.base_color_texture];
            }
            pbr.metallicFactor = m->pbr_metallic_roughness.metallic_factor;
            pbr.roughnessFactor = m->pbr_metallic_roughness.roughness_factor;
            if (m->pbr_metallic_roughness.metallic_roughness_texture.texture) {
                pbr.metallicRoughnessTexture = [self textureParamsFromTextureView:&m->pbr_metallic_roughness.metallic_roughness_texture];
            }
            material.metallicRoughness = pbr;
        } else if (m->has_pbr_specular_glossiness) {
            GLTFPBRSpecularGlossinessParams *pbr = [GLTFPBRSpecularGlossinessParams new];
            float *diffuseFactor = m->pbr_specular_glossiness.diffuse_factor;
            pbr.diffuseFactor = (simd_float4){ diffuseFactor[0], diffuseFactor[1], diffuseFactor[2], diffuseFactor[3] };
            if (m->pbr_specular_glossiness.diffuse_texture.texture) {
                pbr.diffuseTexture = [self textureParamsFromTextureView:&m->pbr_specular_glossiness.diffuse_texture];
            }
            float *specularFactor = m->pbr_specular_glossiness.specular_factor;
            pbr.specularFactor = (simd_float3){ specularFactor[0], specularFactor[1], specularFactor[2] };
            pbr.glossinessFactor = m->pbr_specular_glossiness.glossiness_factor;
            if (m->pbr_specular_glossiness.specular_glossiness_texture.texture) {
                pbr.specularGlossinessTexture = [self textureParamsFromTextureView:&m->pbr_specular_glossiness.specular_glossiness_texture];
            }
            material.specularGlossiness = pbr;
        }
        if (m->has_specular) {
            GLTFSpecularParams *specular = [GLTFSpecularParams new];
            specular.specularFactor = m->specular.specular_factor;
            if (m->specular.specular_texture.texture) {
                specular.specularTexture = [self textureParamsFromTextureView:&m->specular.specular_texture];
            }
            const cgltf_float *specularColorFactor = m->specular.specular_color_factor;
            specular.specularColorFactor = (simd_float3){ specularColorFactor[0], specularColorFactor[1], specularColorFactor[2] };
            if (m->specular.specular_color_texture.texture) {
                specular.specularColorTexture = [self textureParamsFromTextureView:&m->specular.specular_color_texture];
            }
            material.specular = specular;
        }
        if (m->has_transmission) {
            GLTFTransmissionParams *transmission = [GLTFTransmissionParams new];
            transmission.transmissionFactor = m->transmission.transmission_factor;
            if (transmission.transmissionTexture.texture) {
                transmission.transmissionTexture = [self textureParamsFromTextureView:&m->transmission.transmission_texture];
            }
            material.transmission = transmission;
        }
        if (m->has_diffuse_transmission) {
            GLTFDiffuseTransmissionParams *diffuseTransmission = [GLTFDiffuseTransmissionParams new];
            if (m->diffuse_transmission.diffuse_transmission_texture.texture) {
                diffuseTransmission.diffuseTransmissionTexture = [self textureParamsFromTextureView:&m->diffuse_transmission.diffuse_transmission_texture];
            }
            diffuseTransmission.diffuseTransmissionFactor = m->diffuse_transmission.diffuse_transmission_factor;
            if (m->diffuse_transmission.diffuse_transmission_color_texture.texture) {
                diffuseTransmission.diffuseTransmissionColorTexture = [self textureParamsFromTextureView:&m->diffuse_transmission.diffuse_transmission_color_texture];
            }
            const cgltf_float *colorFactorRGB = m->diffuse_transmission.diffuse_transmission_color_factor;
            diffuseTransmission.diffuseTransmissionColorFactor = (simd_float3){ colorFactorRGB[0], colorFactorRGB[1], colorFactorRGB[2] };
            material.diffuseTransmission = diffuseTransmission;
        }
        if (m->has_volume) {
            GLTFVolumeParams *volume = [GLTFVolumeParams new];
            volume.thicknessFactor = m->volume.thickness_factor;
            if (m->volume.thickness_texture.texture) {
                volume.thicknessTexture = [self textureParamsFromTextureView:&m->volume.thickness_texture];
            }
            volume.attenuationDistance = m->volume.attenuation_distance;
            const float *attenuationColor = m->volume.attenuation_color;
            volume.attenuationColor = (simd_float3){ attenuationColor[0], attenuationColor[1], attenuationColor[2] };
            material.volume = volume;
        }
        if (m->has_clearcoat) {
            GLTFClearcoatParams *clearcoat = [GLTFClearcoatParams new];
            clearcoat.clearcoatFactor = m->clearcoat.clearcoat_factor;
            if (m->clearcoat.clearcoat_texture.texture) {
                clearcoat.clearcoatTexture = [self textureParamsFromTextureView:&m->clearcoat.clearcoat_texture];
            }
            clearcoat.clearcoatRoughnessFactor = m->clearcoat.clearcoat_roughness_factor;
            if (m->clearcoat.clearcoat_roughness_texture.texture) {
                clearcoat.clearcoatRoughnessTexture = [self textureParamsFromTextureView:&m->clearcoat.clearcoat_roughness_texture];
            }
            if (m->clearcoat.clearcoat_normal_texture.texture) {
                clearcoat.clearcoatNormalTexture = [self textureParamsFromTextureView:&m->clearcoat.clearcoat_normal_texture];
            }
            material.clearcoat = clearcoat;
        }
        if (m->has_retroreflection) {
            GLTFRetroreflectionParams *retroreflection = [GLTFRetroreflectionParams new];
            retroreflection.retroreflectionFactor = m->retroreflection.retroreflection_factor;
            if (m->retroreflection.retroreflection_texture.texture) {
                retroreflection.retroreflectionTexture = [self textureParamsFromTextureView:&m->retroreflection.retroreflection_texture];
            }
            material.retroreflection = retroreflection;
        }
        if (m->has_sheen) {
            GLTFSheenParams *sheen = [GLTFSheenParams new];
            const cgltf_float *sheenColorFactor = m->sheen.sheen_color_factor;
            sheen.sheenColorFactor = (simd_float3){ sheenColorFactor[0], sheenColorFactor[1], sheenColorFactor[2] };
            if (m->sheen.sheen_color_texture.texture) {
                sheen.sheenColorTexture = [self textureParamsFromTextureView:&m->sheen.sheen_color_texture];
            }
            sheen.sheenRoughnessFactor = m->sheen.sheen_roughness_factor;
            if (m->sheen.sheen_roughness_texture.texture) {
                sheen.sheenRoughnessTexture = [self textureParamsFromTextureView:&m->sheen.sheen_roughness_texture];
            }
            material.sheen = sheen;
        }
        if (m->has_iridescence) {
            GLTFIridescence *iridesence = [GLTFIridescence new];
            iridesence.iridescenceFactor = m->iridescence.iridescence_factor;
            if (m->iridescence.iridescence_texture.texture) {
                iridesence.iridescenceTexture = [self textureParamsFromTextureView:&m->iridescence.iridescence_texture];
            }
            iridesence.iridescenceIndexOfRefraction = m->iridescence.iridescence_ior;
            iridesence.iridescenceThicknessMinimum = m->iridescence.iridescence_thickness_min;
            iridesence.iridescenceThicknessMaximum = m->iridescence.iridescence_thickness_max;
            if (m->iridescence.iridescence_thickness_texture.texture) {
                iridesence.iridescenceThicknessTexture = [self textureParamsFromTextureView:&m->iridescence.iridescence_thickness_texture];
            }
            material.iridescence = iridesence;
        }
        if (m->has_anisotropy) {
            GLTFAnisotropyParams *anisotropy = [GLTFAnisotropyParams new];
            anisotropy.strength = m->anisotropy.anisotropy_strength;
            anisotropy.rotation = m->anisotropy.anisotropy_rotation;
            if (m->anisotropy.anisotropy_texture.texture) {
                anisotropy.anisotropyTexture = [self textureParamsFromTextureView:&m->anisotropy.anisotropy_texture];
            }
            material.anisotropy = anisotropy;
        }
        if (m->unlit) {
            material.unlit = YES;
        }
        material.name = m->name ? GLTFUnescapeJSONString(m->name)
                                : [self.nameGenerator nextUniqueNameWithPrefix:@"Material"];
        material.extensions = GLTFConvertExtensions(m->extensions, m->extensions_count, nil);
        material.extras = GLTFObjectFromExtras(gltf->json, m->extras, nil);
        [materials addObject:material];
    }
    return materials;
}

- (NSArray *)convertMaterialVariants {
    if (gltf->variants_count > 0) {
        NSMutableArray *variants = [NSMutableArray arrayWithCapacity:gltf->variants_count];
        for (int i = 0; i < gltf->variants_count; ++i) {
            cgltf_material_variant *v = gltf->variants + i;
            NSString *name = [NSString stringWithUTF8String:v->name ?: "" ];
            GLTFMaterialVariant *variant = [[GLTFMaterialVariant alloc] initWithName:name];
            variant.extras = GLTFObjectFromExtras(gltf->json, v->extras, nil);
            [variants addObject:variant];
        }
        return variants;
    }
    return nil;
}

- (NSArray *)convertMeshes
{
    NSMutableArray *meshes = [NSMutableArray arrayWithCapacity:gltf->meshes_count];
    for (int i = 0; i < gltf->meshes_count; ++i) {
        cgltf_mesh *m = gltf->meshes + i;
        GLTFMesh *mesh = [GLTFMesh new];
        NSMutableArray *primitives = [NSMutableArray array];
        for (int j = 0; j < m->primitives_count; ++j) {
            cgltf_primitive *p = m->primitives + j;
            GLTFPrimitiveType type = GLTFPrimitiveTypeFromType(p->type);
            GLTFPrimitive *dracoPrimitive = nil;
            if (p->has_draco_mesh_compression && GLTFAsset.dracoDecompressorClassName != nil) {
                Class DecompressorClass = NSClassFromString(GLTFAsset.dracoDecompressorClassName);
                cgltf_draco_mesh_compression *draco = &p->draco_mesh_compression;
                size_t bufferViewIndex = cgltf_buffer_view_index(gltf, draco->buffer_view);
                GLTFBufferView *bufferView = self.asset.bufferViews[bufferViewIndex];
                NSMutableDictionary *dracoAttributes = [NSMutableDictionary dictionary];
                for (int k = 0; k < draco->attributes_count; ++k) {
                    cgltf_attribute *a = draco->attributes + k;
                    NSString *attrName = [NSString stringWithUTF8String:a->name];
                    NSInteger attrIndex = cgltf_accessor_index(gltf, a->data);
                    dracoAttributes[attrName] = @(attrIndex);
                }
                dracoPrimitive = [DecompressorClass newPrimitiveForCompressedBufferView:bufferView
                                                                           attributeMap:dracoAttributes];
            }
            NSMutableArray *attributes = [NSMutableArray array];
            for (int k = 0; k < p->attributes_count; ++k) {
                cgltf_attribute *a = p->attributes + k;
                NSString *attrName = [NSString stringWithUTF8String:a->name];
                size_t attrIndex = cgltf_accessor_index(gltf, a->data);
                GLTFAccessor *attrAccessor = self.asset.accessors[attrIndex];
                GLTFAttribute *_Nullable attribute = [dracoPrimitive attributeForName:attrName];
                if (attribute == nil) {
                    attribute = [[GLTFAttribute alloc] initWithName:attrName accessor:attrAccessor];
                }
                [attributes addObject:attribute];
            }
            GLTFPrimitive *primitive = nil;
            if (p->indices) {
                size_t accessorIndex = cgltf_accessor_index(gltf, p->indices);
                GLTFAccessor *indices = dracoPrimitive.indices ?: self.asset.accessors[accessorIndex];
                primitive = [[GLTFPrimitive alloc] initWithPrimitiveType:type attributes:attributes indices:indices];
            } else {
                primitive = [[GLTFPrimitive alloc] initWithPrimitiveType:type attributes:attributes];
            }
            if (p->material) {
                size_t materialIndex = cgltf_material_index(gltf, p->material);
                primitive.material = self.asset.materials[materialIndex];
            }
            NSMutableArray<NSArray<GLTFAttribute *> *> *targets = [NSMutableArray array];
            for (int k = 0; k < p->targets_count; ++k) {
                NSMutableArray<GLTFAttribute *> *target = [NSMutableArray array];
                cgltf_morph_target *mt = p->targets + k;
                for (int l = 0; l < mt->attributes_count; ++l) {
                    cgltf_attribute *a = mt->attributes + l;
                    NSString *attrName = [NSString stringWithUTF8String:a->name];
                    size_t attrIndex = cgltf_accessor_index(gltf, a->data);
                    GLTFAccessor *attrAccessor = self.asset.accessors[attrIndex];
                    GLTFAttribute *attr = [[GLTFAttribute alloc] initWithName:attrName accessor:attrAccessor];
                    [target addObject:attr];
                }
                [targets addObject:[target copy]];
            }
            if (p->has_gaussian_splatting) {
                const cgltf_gaussian_splatting *gs = &p->gaussian_splatting;
                if (gs) {
                    GLTFGaussianSplatting *splatting = [GLTFGaussianSplatting new];
                    if (gs->kernel) {
                        splatting.kernel = [NSString stringWithCString:gs->kernel encoding:NSUTF8StringEncoding];
                    }
                    if (gs->color_space) {
                        splatting.colorSpace = [NSString stringWithCString:gs->color_space encoding:NSUTF8StringEncoding];
                    }
                    if (gs->sorting_method) {
                        splatting.sortingMethod = [NSString stringWithCString:gs->sorting_method encoding:NSUTF8StringEncoding];
                    }
                    if (gs->projection) {
                        splatting.projection = [NSString stringWithCString:gs->projection encoding:NSUTF8StringEncoding];
                    }
                    splatting.extras = GLTFObjectFromExtras(gltf->json, gs->extras, nil);
                    splatting.extensions = GLTFConvertExtensions(gs->extensions, gs->extensions_count, nil);
                    primitive.gaussianSplatting = splatting;
                }
            }
            if (p->mappings_count > 0) {
                NSMutableArray *materialMappings = [NSMutableArray arrayWithCapacity:p->mappings_count];
                for (int k = 0; k < p->mappings_count; ++k) {
                    cgltf_material_mapping *mm = p->mappings + k;
                    size_t materialIndex = cgltf_material_index(gltf, mm->material);
                    GLTFMaterial *material = self.asset.materials[materialIndex];
                    GLTFMaterialVariant *variant = self.asset.materialVariants[mm->variant];
                    GLTFMaterialMapping *mapping = [[GLTFMaterialMapping alloc] initWithMaterial:material variant:variant];
                    mapping.extras = GLTFObjectFromExtras(gltf->json, mm->extras, nil);
                    [materialMappings addObject:mapping];
                }
                primitive.materialMappings = materialMappings;
            }
            primitive.targets = targets;
            primitive.extras = GLTFObjectFromExtras(gltf->json, p->extras, nil);
            [primitives addObject:primitive];
        }
        NSMutableArray *weights = [NSMutableArray array];
        for (int j = 0; j < m->weights_count; ++j) {
            cgltf_float *weight = m->weights + j;
            [weights addObject:@(weight[0])];
        }
        if (weights.count > 0) {
            mesh.weights = weights;
        }
        mesh.primitives = primitives;

        NSMutableArray * targetNames = [NSMutableArray array];
        for (int j = 0; j < m->target_names_count; j++)
        {
            [targetNames addObject: [NSString stringWithUTF8String:m->target_names[j]]];
        }
        mesh.targetNames = targetNames;

        mesh.name = m->name ? GLTFUnescapeJSONString(m->name)
                            : [self.nameGenerator nextUniqueNameWithPrefix:@"Mesh"];
        mesh.extensions = GLTFConvertExtensions(m->extensions, m->extensions_count, nil);
        mesh.extras = GLTFObjectFromExtras(gltf->json, m->extras, nil);
        [meshes addObject:mesh];
    }
    return meshes;
}

- (NSArray<GLTFShape *> *)convertShapes
{
    NSMutableArray *shapes = [NSMutableArray arrayWithCapacity:gltf->shapes_count];
    for (cgltf_size i = 0; i < gltf->shapes_count; ++i) {
        const cgltf_shape *s = &gltf->shapes[i];
        GLTFShape *shape;
        switch (s->type) {
            case cgltf_shape_type_box: {
                GLTFBoxShape *value = [GLTFBoxShape new];
                value.size = simd_make_float3(s->size[0], s->size[1], s->size[2]);
                shape = value;
                break;
            }
            case cgltf_shape_type_sphere: {
                GLTFSphereShape *value = [GLTFSphereShape new];
                value.radius = s->radius;
                shape = value;
                break;
            }
            case cgltf_shape_type_capsule: {
                GLTFCapsuleShape *value = [GLTFCapsuleShape new];
                value.height = s->height;
                value.radiusTop = s->radius_top;
                value.radiusBottom = s->radius_bottom;
                shape = value;
                break;
            }
            case cgltf_shape_type_cylinder: {
                GLTFCylinderShape *value = [GLTFCylinderShape new];
                value.height = s->height;
                value.radiusTop = s->radius_top;
                value.radiusBottom = s->radius_bottom;
                shape = value;
                break;
            }
            case cgltf_shape_type_plane: {
                GLTFPlaneShape *value = [GLTFPlaneShape new];
                value.sizeX = s->size_x ?: INFINITY;
                value.sizeZ = s->size_z ?: INFINITY;
                shape = value;
                break;
            }
            case cgltf_shape_type_mesh:
            case cgltf_shape_type_convex_mesh: {
                GLTFMeshShape *value = s->type == cgltf_shape_type_mesh ? [GLTFMeshShape new] : [GLTFConvexMeshShape new];
                value.mesh = self.asset.meshes[cgltf_mesh_index(gltf, s->mesh)];
                shape = value;
                break;
            }
            case cgltf_shape_type_custom:
                shape = [GLTFShape new];
                shape.customType = GLTFUnescapeJSONString(s->custom_type);
                break;
        }
        shape.name = s->name ? GLTFUnescapeJSONString(s->name) : [self.nameGenerator nextUniqueNameWithPrefix:@"Shape"];
        shape.extensions = GLTFConvertExtensions(s->extensions, s->extensions_count, nil);
        shape.extras = GLTFObjectFromExtras(gltf->json, s->extras, nil);
        [shapes addObject:shape];
    }
    return shapes;
}

- (NSArray *)convertCameras
{
    NSMutableArray *cameras = [NSMutableArray array];
    for (int i = 0; i < gltf->cameras_count; ++i) {
        cgltf_camera *c = gltf->cameras + i;
        GLTFCamera *camera = nil;
        if (c->type == cgltf_camera_type_orthographic) {
            GLTFOrthographicProjectionParams *params = [GLTFOrthographicProjectionParams new];
            params.xMag = c->data.orthographic.xmag;
            params.yMag = c->data.orthographic.ymag;
            camera = [[GLTFCamera alloc] initWithOrthographicProjection:params];
            camera.zNear = c->data.orthographic.znear;
            camera.zFar = c->data.orthographic.zfar;
        } else if (c->type == cgltf_camera_type_perspective) {
            GLTFPerspectiveProjectionParams *params = [GLTFPerspectiveProjectionParams new];
            params.yFOV = c->data.perspective.yfov;
            if (c->data.perspective.has_aspect_ratio) {
                params.aspectRatio = c->data.perspective.aspect_ratio;
            }
            camera = [[GLTFCamera alloc] initWithPerspectiveProjection:params];
            camera.zNear = c->data.perspective.znear;
            if (c->data.perspective.has_zfar) {
                camera.zFar = c->data.perspective.zfar;
            } else {
                camera.zFar = INFINITY;
            }
        } else {
            camera = [GLTFCamera new]; // Got an invalid camera, so just make a dummy to occupy the slot
        }
        camera.name = c->name ? GLTFUnescapeJSONString(c->name)
                              : [self.nameGenerator nextUniqueNameWithPrefix:@"Camera"];
        camera.extensions = GLTFConvertExtensions(c->extensions, c->extensions_count, nil);
        camera.extras = GLTFObjectFromExtras(gltf->json, c->extras, nil);
        [cameras addObject:camera];
    }
    return cameras;
}

- (NSArray *)convertLights
{
    NSMutableArray *lights = [NSMutableArray array];
    for (int i = 0; i < gltf->lights_count; ++i) {
        cgltf_light *l = gltf->lights + i;
        GLTFLight *light = [[GLTFLight alloc] initWithType:GLTFLightTypeForType(l->type)];
        light.color = (simd_float3){ l->color[0], l->color[1], l->color[2] };
        light.intensity = l->intensity;
        light.range = l->range;
        if (l->type == cgltf_light_type_spot) {
            light.innerConeAngle = l->spot_inner_cone_angle;
            light.outerConeAngle = l->spot_outer_cone_angle;
        }
        [lights addObject:light];
    }
    return lights;
}

- (NSArray *)convertNodes
{
    NSMutableArray *nodes = [NSMutableArray array];
    for (int i = 0; i < gltf->nodes_count; ++i) {
        cgltf_node *n = gltf->nodes + i;
        GLTFNode *node = [GLTFNode new];
        if (n->external_asset) {
            node.externalAsset = self.asset.externalAssets[n->external_asset - gltf->external_assets];
        }
        node.hoverable = n->hoverable;
        node.selectable = n->selectable;
        if (n->bounding_volume) {
            const cgltf_bounding_volume *v = n->bounding_volume;
            GLTFShape *shape = self.asset.shapes[v->shape - gltf->shapes];
            GLTFBoundingVolume *volume = [[GLTFBoundingVolume alloc] initWithShape:shape];
            volume.translation = simd_make_float3(v->translation[0], v->translation[1], v->translation[2]);
            volume.rotation = simd_quaternion(v->rotation[0], v->rotation[1], v->rotation[2], v->rotation[3]);
            volume.scale = simd_make_float3(v->scale[0], v->scale[1], v->scale[2]);
            volume.extensions = GLTFConvertExtensions(v->extensions, v->extensions_count, nil);
            volume.extras = GLTFObjectFromExtras(gltf->json, v->extras, nil);
            node.boundingVolume = volume;
        }
        node.visible = n->visible;
        if (n->camera) {
            size_t cameraIndex = cgltf_camera_index(gltf, n->camera);
            node.camera = self.asset.cameras[cameraIndex];
        }
        if (n->light) {
            size_t lightIndex = cgltf_light_index(gltf, n->light);
            node.light = self.asset.lights[lightIndex];
        }
        if (n->mesh) {
            size_t meshIndex = cgltf_mesh_index(gltf, n->mesh);
            node.mesh = self.asset.meshes[meshIndex];
        }
        if (n->has_matrix) {
            simd_float4x4 transform;
            memcpy(&transform, n->matrix, sizeof(float) * 16);
            node.matrix = transform;
            float sx = simd_length(transform.columns[0].xyz);
            float sy = simd_length(transform.columns[1].xyz);
            float sz = simd_length(transform.columns[2].xyz);
            node.scale = simd_make_float3(sx, sy, sz);
            node.rotation = simd_quaternion(transform);
            node.translation = transform.columns[3].xyz;
        } else {
            if (n->has_translation) {
                node.translation = simd_make_float3(n->translation[0], n->translation[1], n->translation[2]);
            }
            if (n->has_scale) {
                node.scale = simd_make_float3(n->scale[0], n->scale[1], n->scale[2]);
            }
            if (n->has_rotation) {
                node.rotation = simd_quaternion(n->rotation[0], n->rotation[1], n->rotation[2], n->rotation[3]);
            }
            float m[16];
            cgltf_node_transform_local(n, &m[0]);
            simd_float4x4 transform;
            memcpy(&transform, m, sizeof(float) * 16);
            node.matrix = transform;
        }
        if (n->weights_count > 0) {
            NSMutableArray *weights = [NSMutableArray arrayWithCapacity:n->weights_count];
            for (size_t j = 0; j < n->weights_count; ++j) {
                [weights addObject:@(n->weights[j])];
            }
            node.weights = weights;
        }
        if (n->has_mesh_gpu_instancing) {
            cgltf_mesh_gpu_instancing *mi = &n->mesh_gpu_instancing;
            NSMutableArray *attributes = [NSMutableArray array];
            for (int j = 0; j < mi->attributes_count; ++j) {
                cgltf_attribute *a = mi->attributes + j;
                NSString *attrName = [NSString stringWithUTF8String:a->name];
                size_t attrIndex = cgltf_accessor_index(gltf, a->data);
                GLTFAccessor *attrAccessor = self.asset.accessors[attrIndex];
                GLTFAttribute *attr = [[GLTFAttribute alloc] initWithName:attrName accessor:attrAccessor];
                [attributes addObject:attr];
            }
            GLTFMeshInstances *instances = [GLTFMeshInstances new];
            instances.attributes = [attributes copy];
            node.meshInstances = instances;
        }
        node.name = n->name ? GLTFUnescapeJSONString(n->name)
                            : [self.nameGenerator nextUniqueNameWithPrefix:@"Node"];
        node.extensions = GLTFConvertExtensions(n->extensions, n->extensions_count, nil);
        node.extras = GLTFObjectFromExtras(gltf->json, n->extras, nil);
        [nodes addObject:node];
    }
    for (int i = 0; i < gltf->nodes_count; ++i) {
        cgltf_node *n = gltf->nodes + i;
        GLTFNode *node = nodes[i];
        if (n->children_count > 0) {
            NSMutableArray *children = [NSMutableArray arrayWithCapacity:n->children_count];
            for (int j = 0; j < n->children_count; ++j) {
                size_t childIndex = cgltf_node_index(gltf, n->children[j]);
                GLTFNode *child = nodes[childIndex];
                [children addObject:child];
            }
            node.childNodes = children; // Automatically creates inverse child->parent reference
        }
    }
    return nodes;
}

- (NSArray *)convertSkins
{
    NSMutableArray *skins = [NSMutableArray array];
    for (int i = 0; i < gltf->skins_count; ++i) {
        cgltf_skin *s = gltf->skins + i;
        NSMutableArray *joints = [NSMutableArray arrayWithCapacity:s->joints_count];
        for (int j = 0; j < s->joints_count; ++j) {
            size_t jointIndex = cgltf_node_index(gltf, s->joints[j]);
            GLTFNode *joint = self.asset.nodes[jointIndex];
            joint.isJoint = YES;
            [joints addObject:joint];
        }
        GLTFSkin *skin = [[GLTFSkin alloc] initWithJoints:joints];
        if (s->inverse_bind_matrices) {
            size_t ibmIndex = cgltf_accessor_index(gltf, s->inverse_bind_matrices);
            GLTFAccessor *ibms = self.asset.accessors[ibmIndex];
            skin.inverseBindMatrices = ibms;
        }
        if (s->skeleton) {
            size_t skeletonIndex = cgltf_node_index(gltf, s->skeleton);
            GLTFNode *skeletonRoot = self.asset.nodes[skeletonIndex];
            skin.skeleton = skeletonRoot;
        }
        skin.name = s->name ? GLTFUnescapeJSONString(s->name)
                            : [self.nameGenerator nextUniqueNameWithPrefix:@"Skin"];
        skin.extensions = GLTFConvertExtensions(s->extensions, s->extensions_count, nil);
        skin.extras = GLTFObjectFromExtras(gltf->json, s->extras, nil);
        [skins addObject:skin];
    }

    for (int i = 0; i < gltf->nodes_count; ++i) {
        cgltf_node *n = gltf->nodes + i;
        GLTFNode *node = self.asset.nodes[i];
        if (n->skin) {
            size_t skinIndex = cgltf_skin_index(gltf, n->skin);
            node.skin = skins[skinIndex];
        }
    }

    return skins;
}

- (NSArray *)convertAnimations
{
    NSMutableArray *animations = [NSMutableArray array];
    for (int i = 0; i < gltf->animations_count; ++i) {
        cgltf_animation *a = gltf->animations + i;
        NSMutableArray<GLTFAnimationSampler *> *samplers = [NSMutableArray arrayWithCapacity:a->samplers_count];
        for (int j = 0; j < a->samplers_count; ++j) {
            cgltf_animation_sampler *s = a->samplers + j;
            size_t inputIndex = cgltf_accessor_index(gltf, s->input);
            GLTFAccessor *input = self.asset.accessors[inputIndex];
            size_t outputIndex = cgltf_accessor_index(gltf, s->output);
            GLTFAccessor *output = self.asset.accessors[outputIndex];
            GLTFAnimationSampler *sampler = [[GLTFAnimationSampler alloc] initWithInput:input output:output];
            sampler.interpolationMode = GLTFInterpolationModeForType(s->interpolation);
            [samplers addObject:sampler];
        }
        NSMutableArray<GLTFAnimationChannel *> *channels = [NSMutableArray arrayWithCapacity:a->channels_count];
        for (int j = 0; j < a->channels_count; ++j) {
            cgltf_animation_channel *c = a->channels + j;
            // KHR_node_visibility overrides the core property, so animating it has no effect.
            if (c->target_path == cgltf_animation_path_type_visible && c->target_node &&
                c->target_node->has_node_visibility) {
                continue;
            }
            NSString *targetPath = GLTFTargetPathForPath(c->target_path);
            GLTFAnimationTarget *target = [[GLTFAnimationTarget alloc] initWithPath:targetPath];
            if (c->target_pointer) {
                target.pointer = GLTFUnescapeJSONString(c->target_pointer);
            }
            if (c->target_node) {
                size_t targetIndex = cgltf_node_index(gltf, c->target_node);
                GLTFNode *targetNode = self.asset.nodes[targetIndex];
                target.node = targetNode;
            }
            size_t samplerIndex = cgltf_animation_sampler_index(a, c->sampler);
            GLTFAnimationSampler *sampler = samplers[samplerIndex];
            GLTFAnimationChannel *channel = [[GLTFAnimationChannel alloc] initWithTarget:target sampler:sampler];
            channel.extensions = GLTFConvertExtensions(c->extensions, c->extensions_count, nil);
            channel.extras = GLTFObjectFromExtras(gltf->json, c->extras, nil);
            [channels addObject:channel];
        }
        GLTFAnimation *animation = [[GLTFAnimation alloc] initWithChannels:channels samplers:samplers];
        animation.name = a->name ? GLTFUnescapeJSONString(a->name)
                                 : [self.nameGenerator nextUniqueNameWithPrefix:@"Animation"];
        animation.extensions = GLTFConvertExtensions(a->extensions, a->extensions_count, nil);
        animation.extras = GLTFObjectFromExtras(gltf->json, a->extras, nil);
        [animations addObject:animation];
    }
    return animations;
}

- (NSArray *)convertScenes
{
    NSMutableArray *scenes = [NSMutableArray array];
    for (int i = 0; i < gltf->scenes_count; ++i) {
        cgltf_scene *s = gltf->scenes + i;
        GLTFScene *scene = [GLTFScene new];
        NSMutableArray *rootNodes = [NSMutableArray arrayWithCapacity:s->nodes_count];
        for (int j = 0; j < s->nodes_count; ++j) {
            size_t nodeIndex = cgltf_node_index(gltf, s->nodes[j]);
            GLTFNode *node = self.asset.nodes[nodeIndex];
            [rootNodes addObject:node];
        }
        scene.nodes = rootNodes;
        scene.name = s->name ? GLTFUnescapeJSONString(s->name)
                             : [self.nameGenerator nextUniqueNameWithPrefix:@"Scene"];
        scene.extensions = GLTFConvertExtensions(s->extensions, s->extensions_count, nil);
        scene.extras = GLTFObjectFromExtras(gltf->json, s->extras, nil);
        [scenes addObject:scene];
    }
    return scenes;
}

- (BOOL)validateRequiredExtensions:(NSError **)error {
    NSMutableArray *supportedExtensions = [NSMutableArray arrayWithObjects:
        GLTFExtensionEXTMeshoptCompression,
        @"EXT_mesh_gpu_instancing",
        @"EXT_texture_webp",
        @"KHR_animation_pointer",
        @"KHR_gaussian_splatting",
        @"KHR_lights_punctual",
        @"KHR_materials_anisotropy",
        @"KHR_materials_clearcoat",
        @"KHR_materials_diffuse_transmission",
        @"KHR_materials_dispersion",
        @"KHR_materials_emissive_strength",
        @"KHR_materials_ior",
        @"KHR_materials_iridescence",
        @"KHR_materials_retroreflection",
        @"KHR_materials_sheen",
        @"KHR_materials_specular",
        @"KHR_materials_transmission",
        @"KHR_materials_unlit",
        @"KHR_materials_variants",
        @"KHR_materials_volume",
        @"KHR_mesh_quantization",
        @"KHR_node_hoverability",
        @"KHR_node_selectability",
        @"KHR_node_visibility",
        @"KHR_texture_transform",
        @"KHR_materials_pbrSpecularGlossiness", // deprecated
        nil
    ];
    if ([GLTFAsset dracoDecompressorClassName] != nil) {
        [supportedExtensions addObject:@"KHR_draco_mesh_compression"];
    }
#if defined(GLTF_BUILD_WITH_KTX2)
    [supportedExtensions addObject:@"KHR_texture_basisu"];
#endif
    NSMutableArray *unsupportedExtensions = [NSMutableArray array];
    for (NSString *requiredExtension in self.asset.extensionsRequired) {
        if (![supportedExtensions containsObject:requiredExtension]) {
            [unsupportedExtensions addObject:requiredExtension];
        }
    }
    if (unsupportedExtensions.count > 0) {
        if (error != nil) {
            NSString *description = [NSString stringWithFormat:@"Asset contains unsupported required extensions: %@",
                                     unsupportedExtensions];
            *error = [NSError errorWithDomain:GLTFErrorDomain code:GLTFErrorCodeUnsupportedExtension userInfo:@{
                NSLocalizedDescriptionKey : description
            }];
        }
    }
    return (unsupportedExtensions.count == 0);
}

- (BOOL)convertAsset:(NSError **)error source:(NSData *)source {
    self.asset = [GLTFAsset new];
    self.asset.url = self.assetURL;
    self.asset.glbVersion = gltf->glb_version;
    cgltf_asset *meta = &gltf->asset;
    if (meta->copyright) {
        self.asset.copyright = GLTFUnescapeJSONString(meta->copyright);
    }
    if (meta->generator) {
        self.asset.generator = GLTFUnescapeJSONString(meta->generator);
    }
    if (meta->min_version) {
        self.asset.minVersion = GLTFUnescapeJSONString(meta->min_version);
    }
    if (meta->version) {
        self.asset.version = GLTFUnescapeJSONString(meta->version);
    }
    if (gltf->extensions_used_count > 0) {
        NSMutableArray *extensionsUsed = [NSMutableArray arrayWithCapacity:gltf->extensions_used_count];
        for (int i = 0; i < gltf->extensions_used_count; ++i) {
            NSString *extension = [NSString stringWithUTF8String:gltf->extensions_used[i]];
            [extensionsUsed addObject:extension];
        }
        self.asset.extensionsUsed = extensionsUsed;
    }
    if (gltf->extensions_required_count > 0) {
        NSMutableArray *extensionsRequired = [NSMutableArray arrayWithCapacity:gltf->extensions_required_count];
        for (int i = 0; i < gltf->extensions_required_count; ++i) {
            NSString *extension = [NSString stringWithUTF8String:gltf->extensions_required[i]];
            [extensionsRequired addObject:extension];
        }
        self.asset.extensionsRequired = extensionsRequired;
    }
    if(![self validateRequiredExtensions:error]) {
        return NO;
    }
    self.asset.rootExtensions = GLTFConvertExtensions(gltf->data_extensions, gltf->data_extensions_count, nil);
    self.asset.rootExtras = GLTFObjectFromExtras(gltf->json, gltf->extras, nil);
    self.asset.extensions = GLTFConvertExtensions(meta->extensions, meta->extensions_count, nil);
    self.asset.extras = GLTFObjectFromExtras(gltf->json, meta->extras, nil);
    self.asset.buffers = [self convertBuffers:source];
    self.asset.bufferViews = [self convertBufferViews];
    [self convertFileReferences];
    self.asset.accessors = [self convertAccessors];
    self.asset.samplers = [self convertTextureSamplers];
    self.asset.images = [self convertImages];
    if (meta->thumbnail) {
        self.asset.thumbnail = self.asset.images[cgltf_image_index(gltf, meta->thumbnail)];
    }
    self.asset.textures = [self convertTextures];
    self.asset.materials = [self convertMaterials];
    self.asset.materialVariants = [self convertMaterialVariants];
    self.asset.meshes = [self convertMeshes];
    self.asset.shapes = [self convertShapes];
    self.asset.cameras = [self convertCameras];
    self.asset.lights = [self convertLights];
    self.asset.nodes = [self convertNodes];
    self.asset.skins = [self convertSkins];
    self.asset.animations = [self convertAnimations];
    self.asset.scenes = [self convertScenes];
    if (gltf->unique_ids_count > 0) {
        NSMutableDictionary<NSString *, GLTFUniqueID *> *uniqueIds = [NSMutableDictionary dictionaryWithCapacity:gltf->unique_ids_count];
        for (cgltf_size i = 0; i < gltf->unique_ids_count; ++i) {
            cgltf_unique_id *u = &gltf->unique_ids[i];
            NSString *key = [NSString stringWithUTF8String:u->key];
            NSString *pointer = [NSString stringWithUTF8String:u->pointer];
            GLTFUniqueID *uniqueId = [[GLTFUniqueID alloc] initWithPointer:pointer];
            uniqueId.extensions = GLTFConvertExtensions(u->extensions, u->extensions_count, nil);
            uniqueId.extras = GLTFObjectFromExtras(gltf->json, u->extras, nil);
            uniqueIds[key] = uniqueId;
        }
        self.asset.uniqueIds = uniqueIds;
    }
    if (gltf->scene) {
        size_t sceneIndex = cgltf_scene_index(gltf, gltf->scene);
        GLTFScene *scene = self.asset.scenes[sceneIndex];
        self.asset.defaultScene = scene;
    } else if (!self.parentReader) {
        self.asset.defaultScene = self.asset.scenes.firstObject;
    }
    return [self instantiateExternalAssets:error];
}

@end
