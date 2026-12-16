#include "texturecache.hpp"

#include "incrementalsweep.hpp"

#include <algorithm>
#include <optional>
#include <vector>

#include <osg/Image>
#include <osg/Texture>
#include <osg/Texture1D>

#include <components/debug/debuglog.hpp>

namespace Metal
{
    namespace
    {
        struct Format
        {
            MTLPixelFormat mPixelFormat = MTLPixelFormatInvalid;
            MTLTextureSwizzleChannels mSwizzle = MTLTextureSwizzleChannelsDefault;
            // Bytes per 4x4 block for block-compressed formats, 0 otherwise.
            std::size_t mBlockBytes = 0;
            // 3-channel source data is expanded to 4 channels, which Metal requires.
            bool mExpandToFourChannels = false;
        };

        MTLTextureSwizzleChannels swizzle(
            MTLTextureSwizzle r, MTLTextureSwizzle g, MTLTextureSwizzle b, MTLTextureSwizzle a)
        {
            return MTLTextureSwizzleChannelsMake(r, g, b, a);
        }

        std::optional<Format> getFormat(id<MTLDevice> device, const osg::Image& image)
        {
            const GLenum pixelFormat = image.getPixelFormat();

            if (image.isCompressed())
            {
                if (!device.supportsBCTextureCompression)
                    return std::nullopt;

                switch (pixelFormat)
                {
                    case GL_COMPRESSED_RGB_S3TC_DXT1_EXT:
                        return Format{ MTLPixelFormatBC1_RGBA,
                            swizzle(MTLTextureSwizzleRed, MTLTextureSwizzleGreen, MTLTextureSwizzleBlue,
                                MTLTextureSwizzleOne),
                            8 };
                    case GL_COMPRESSED_RGBA_S3TC_DXT1_EXT:
                        return Format{ MTLPixelFormatBC1_RGBA, MTLTextureSwizzleChannelsDefault, 8 };
                    case GL_COMPRESSED_RGBA_S3TC_DXT3_EXT:
                        return Format{ MTLPixelFormatBC2_RGBA, MTLTextureSwizzleChannelsDefault, 16 };
                    case GL_COMPRESSED_RGBA_S3TC_DXT5_EXT:
                        return Format{ MTLPixelFormatBC3_RGBA, MTLTextureSwizzleChannelsDefault, 16 };
                    default:
                        return std::nullopt;
                }
            }

            if (image.getDataType() != GL_UNSIGNED_BYTE)
                return std::nullopt;

            switch (pixelFormat)
            {
                case GL_RGBA:
                    return Format{ MTLPixelFormatRGBA8Unorm };
                case GL_BGRA:
                    return Format{ MTLPixelFormatBGRA8Unorm };
                case GL_RGB:
                    return Format{ MTLPixelFormatRGBA8Unorm, MTLTextureSwizzleChannelsDefault, 0, true };
                case GL_BGR:
                    return Format{ MTLPixelFormatBGRA8Unorm, MTLTextureSwizzleChannelsDefault, 0, true };
                case GL_LUMINANCE:
                    return Format{ MTLPixelFormatR8Unorm,
                        swizzle(MTLTextureSwizzleRed, MTLTextureSwizzleRed, MTLTextureSwizzleRed,
                            MTLTextureSwizzleOne) };
                case GL_LUMINANCE_ALPHA:
                    return Format{ MTLPixelFormatRG8Unorm,
                        swizzle(MTLTextureSwizzleRed, MTLTextureSwizzleRed, MTLTextureSwizzleRed,
                            MTLTextureSwizzleGreen) };
                case GL_ALPHA:
                    return Format{ MTLPixelFormatR8Unorm,
                        swizzle(MTLTextureSwizzleZero, MTLTextureSwizzleZero, MTLTextureSwizzleZero,
                            MTLTextureSwizzleRed) };
                case GL_RED:
                    return Format{ MTLPixelFormatR8Unorm };
                case GL_RG:
                    return Format{ MTLPixelFormatRG8Unorm };
                default:
                    return std::nullopt;
            }
        }

        MTLSamplerAddressMode toAddressMode(osg::Texture::WrapMode mode)
        {
            switch (mode)
            {
                case osg::Texture::REPEAT:
                    return MTLSamplerAddressModeRepeat;
                case osg::Texture::MIRROR:
                    return MTLSamplerAddressModeMirrorRepeat;
                case osg::Texture::CLAMP_TO_BORDER:
                    return MTLSamplerAddressModeClampToBorderColor;
                case osg::Texture::CLAMP:
                case osg::Texture::CLAMP_TO_EDGE:
                    return MTLSamplerAddressModeClampToEdge;
            }
            return MTLSamplerAddressModeClampToEdge;
        }

        bool isLinear(osg::Texture::FilterMode mode)
        {
            return mode == osg::Texture::LINEAR || mode == osg::Texture::LINEAR_MIPMAP_LINEAR
                || mode == osg::Texture::LINEAR_MIPMAP_NEAREST;
        }

        MTLSamplerMipFilter toMipFilter(osg::Texture::FilterMode mode)
        {
            switch (mode)
            {
                case osg::Texture::LINEAR_MIPMAP_LINEAR:
                case osg::Texture::NEAREST_MIPMAP_LINEAR:
                    return MTLSamplerMipFilterLinear;
                case osg::Texture::LINEAR_MIPMAP_NEAREST:
                case osg::Texture::NEAREST_MIPMAP_NEAREST:
                    return MTLSamplerMipFilterNearest;
                default:
                    return MTLSamplerMipFilterNotMipmapped;
            }
        }
    }

    TextureCache::TextureCache(id<MTLDevice> device, id<MTLCommandQueue> queue)
        : mDevice(device)
        , mQueue(queue)
    {
        MTLTextureDescriptor* descriptor =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:1
                                                              height:1
                                                           mipmapped:NO];
        descriptor.usage = MTLTextureUsageShaderRead;
        mFallbackTexture = [mDevice newTextureWithDescriptor:descriptor];
        const std::uint8_t black[4] = { 0, 0, 0, 255 };
        [mFallbackTexture replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:black bytesPerRow:4];
        mFallbackTexture.label = @"Fallback texture";

        MTLSamplerDescriptor* samplerDescriptor = [MTLSamplerDescriptor new];
        mFallbackSampler = [mDevice newSamplerStateWithDescriptor:samplerDescriptor];
    }

    id<MTLTexture> TextureCache::getTexture(osg::Texture& texture)
    {
        if (const auto target = mRenderTargets.find(static_cast<const osg::Object*>(&texture));
            target != mRenderTargets.end() && target->second.mSource.get() == &texture)
            return target->second.mTexture;

        const osg::Image* image = texture.getNumImages() > 0 ? texture.getImage(0) : nullptr;
        if (image == nullptr || image->data() == nullptr)
            return nil;

        Entry& entry = mTextures[&texture];
        if (entry.mSource.get() == &texture && entry.mImage == image
            && entry.mModifiedCount == image->getModifiedCount())
            return entry.mTexture;

        entry.mSource = &texture;
        entry.mImage = image;
        entry.mModifiedCount = image->getModifiedCount();
        if (texture.getTextureTarget() == GL_TEXTURE_3D || texture.getTextureTarget() == GL_TEXTURE_1D)
        {
            entry.mTexture = uploadVolume(
                *image, texture.getTextureTarget() == GL_TEXTURE_3D ? MTLTextureType3D : MTLTextureType1D);
            return entry.mTexture;
        }
        // OpenGL generates missing mipmaps for textures that sample them, so do the same.
        const bool generateMipmaps = toMipFilter(texture.getFilter(osg::Texture::MIN_FILTER)) != MTLSamplerMipFilterNotMipmapped
            && image->getNumMipmapLevels() == 1 && !image->isCompressed();
        entry.mTexture = upload(*image, generateMipmaps);
        return entry.mTexture;
    }

    id<MTLTexture> TextureCache::getFallbackTexture(MTLTextureType type)
    {
        if (type == MTLTextureType2D)
            return mFallbackTexture;
        if (const auto found = mTypedFallbackTextures.find(type); found != mTypedFallbackTextures.end())
            return found->second;

        MTLTextureDescriptor* descriptor = [MTLTextureDescriptor new];
        descriptor.textureType = type;
        descriptor.pixelFormat = MTLPixelFormatRGBA8Unorm;
        descriptor.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> texture = [mDevice newTextureWithDescriptor:descriptor];
        const std::uint8_t black[4] = { 0, 0, 0, 255 };
        [texture replaceRegion:MTLRegionMake3D(0, 0, 0, 1, 1, 1)
                   mipmapLevel:0
                         slice:0
                     withBytes:black
                   bytesPerRow:4
                 bytesPerImage:4];
        texture.label = @"Fallback texture";
        mTypedFallbackTextures.emplace(type, texture);
        return texture;
    }

    id<MTLTexture> TextureCache::uploadVolume(const osg::Image& image, MTLTextureType type)
    {
        const std::optional<Format> format = getFormat(mDevice, image);
        if (!format || format->mBlockBytes != 0 || image.s() < 1 || image.t() < 1 || image.r() < 1)
        {
            Log(Debug::Warning) << "Metal: unsupported volume image " << image.getFileName();
            return nil;
        }

        const unsigned width = static_cast<unsigned>(image.s());
        const unsigned height = type == MTLTextureType1D ? 1u : static_cast<unsigned>(image.t());
        const unsigned depth = type == MTLTextureType3D ? static_cast<unsigned>(image.r()) : 1u;

        MTLTextureDescriptor* descriptor = [MTLTextureDescriptor new];
        descriptor.textureType = type;
        descriptor.pixelFormat = format->mPixelFormat;
        descriptor.width = width;
        descriptor.height = height;
        descriptor.depth = depth;
        descriptor.usage = MTLTextureUsageShaderRead;
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.swizzle = format->mSwizzle;
        id<MTLTexture> texture = [mDevice newTextureWithDescriptor:descriptor];
        if (texture == nil)
            return nil;

        const NSUInteger sourceRowBytes = osg::Image::computeRowWidthInBytes(
            static_cast<int>(width), image.getPixelFormat(), image.getDataType(), image.getPacking());
        const std::uint8_t* data = image.data();
        if (!format->mExpandToFourChannels)
        {
            [texture replaceRegion:MTLRegionMake3D(0, 0, 0, width, height, depth)
                       mipmapLevel:0
                             slice:0
                         withBytes:data
                       bytesPerRow:sourceRowBytes
                     bytesPerImage:sourceRowBytes * height];
            return texture;
        }

        std::vector<std::uint8_t> expanded(static_cast<std::size_t>(width) * height * depth * 4);
        for (unsigned row = 0; row < height * depth; ++row)
        {
            const std::uint8_t* source = data + row * sourceRowBytes;
            std::uint8_t* destination = expanded.data() + static_cast<std::size_t>(row) * width * 4;
            for (unsigned x = 0; x < width; ++x)
            {
                destination[x * 4 + 0] = source[x * 3 + 0];
                destination[x * 4 + 1] = source[x * 3 + 1];
                destination[x * 4 + 2] = source[x * 3 + 2];
                destination[x * 4 + 3] = 255;
            }
        }
        [texture replaceRegion:MTLRegionMake3D(0, 0, 0, width, height, depth)
                   mipmapLevel:0
                         slice:0
                     withBytes:expanded.data()
                   bytesPerRow:width * 4
                 bytesPerImage:width * 4 * height];
        return texture;
    }

    id<MTLTexture> TextureCache::upload(const osg::Image& image, bool generateMipmaps)
    {
        if (image.r() != 1 || image.s() < 1 || image.t() < 1)
            return nil;

        const std::optional<Format> format = getFormat(mDevice, image);
        if (!format)
        {
            Log(Debug::Warning) << "Metal: unsupported image format 0x" << std::hex << image.getPixelFormat()
                                << " type 0x" << image.getDataType() << std::dec << " for " << image.getFileName();
            return nil;
        }

        const unsigned width = static_cast<unsigned>(image.s());
        const unsigned height = static_cast<unsigned>(image.t());
        unsigned maxLevels = 1;
        while ((std::max(width, height) >> maxLevels) > 0)
            ++maxLevels;
        const unsigned levels = generateMipmaps ? maxLevels : std::min(image.getNumMipmapLevels(), maxLevels);
        const unsigned providedLevels = std::min(image.getNumMipmapLevels(), levels);

        MTLTextureDescriptor* descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format->mPixelFormat
                                                                                              width:width
                                                                                             height:height
                                                                                          mipmapped:NO];
        descriptor.mipmapLevelCount = levels;
        descriptor.usage = MTLTextureUsageShaderRead;
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.swizzle = format->mSwizzle;

        id<MTLTexture> texture = [mDevice newTextureWithDescriptor:descriptor];
        if (texture == nil)
            return nil;
        if (!image.getFileName().empty())
            texture.label = [NSString stringWithUTF8String:image.getFileName().c_str()];

        std::vector<std::uint8_t> expanded;
        for (unsigned level = 0; level < providedLevels; ++level)
        {
            const unsigned levelWidth = std::max(1u, width >> level);
            const unsigned levelHeight = std::max(1u, height >> level);
            const std::uint8_t* data = image.getMipmapData(level);
            const MTLRegion region = MTLRegionMake2D(0, 0, levelWidth, levelHeight);

            if (format->mBlockBytes != 0)
            {
                const NSUInteger bytesPerRow = ((levelWidth + 3) / 4) * format->mBlockBytes;
                [texture replaceRegion:region mipmapLevel:level withBytes:data bytesPerRow:bytesPerRow];
                continue;
            }

            const NSUInteger sourceRowBytes = osg::Image::computeRowWidthInBytes(
                static_cast<int>(levelWidth), image.getPixelFormat(), image.getDataType(), image.getPacking());

            if (!format->mExpandToFourChannels)
            {
                [texture replaceRegion:region mipmapLevel:level withBytes:data bytesPerRow:sourceRowBytes];
                continue;
            }

            expanded.resize(static_cast<std::size_t>(levelWidth) * levelHeight * 4);
            for (unsigned y = 0; y < levelHeight; ++y)
            {
                const std::uint8_t* source = data + y * sourceRowBytes;
                std::uint8_t* destination = expanded.data() + static_cast<std::size_t>(y) * levelWidth * 4;
                for (unsigned x = 0; x < levelWidth; ++x)
                {
                    destination[x * 4 + 0] = source[x * 3 + 0];
                    destination[x * 4 + 1] = source[x * 3 + 1];
                    destination[x * 4 + 2] = source[x * 3 + 2];
                    destination[x * 4 + 3] = 255;
                }
            }
            [texture replaceRegion:region mipmapLevel:level withBytes:expanded.data() bytesPerRow:levelWidth * 4];
        }

        if (providedLevels < levels)
            mPendingMipmaps.push_back(texture);

        return texture;
    }

    id<MTLSamplerState> TextureCache::getSampler(const osg::Texture& texture)
    {
        const osg::Texture::FilterMode minFilter = texture.getFilter(osg::Texture::MIN_FILTER);
        const osg::Texture::FilterMode magFilter = texture.getFilter(osg::Texture::MAG_FILTER);
        const osg::Texture::WrapMode wrapS = texture.getWrap(osg::Texture::WRAP_S);
        const osg::Texture::WrapMode wrapT = texture.getWrap(osg::Texture::WRAP_T);
        const int anisotropy = std::clamp(static_cast<int>(texture.getMaxAnisotropy()), 1, 16);

        const SamplerKey key{ minFilter, magFilter, wrapS, wrapT, anisotropy, 0 };
        const auto found = mSamplers.find(key);
        if (found != mSamplers.end())
            return found->second;

        MTLSamplerDescriptor* descriptor = [MTLSamplerDescriptor new];
        descriptor.minFilter = isLinear(minFilter) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        descriptor.magFilter = isLinear(magFilter) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        descriptor.mipFilter = toMipFilter(minFilter);
        descriptor.sAddressMode = toAddressMode(wrapS);
        descriptor.tAddressMode = toAddressMode(wrapT);
        descriptor.borderColor = MTLSamplerBorderColorTransparentBlack;
        descriptor.maxAnisotropy = static_cast<NSUInteger>(anisotropy);

        id<MTLSamplerState> sampler = [mDevice newSamplerStateWithDescriptor:descriptor];
        mSamplers.emplace(key, sampler);
        return sampler;
    }

    id<MTLTexture> TextureCache::getRenderTarget(const osg::Object& attachment, unsigned width, unsigned height,
        bool mipmapped, bool* created, MTLPixelFormat format)
    {
        RenderTarget& target = mRenderTargets[&attachment];
        const bool reuse = target.mSource.get() == &attachment && target.mTexture != nil
            && target.mTexture.width == width && target.mTexture.height == height
            && target.mTexture.pixelFormat == format;
        if (created != nullptr)
            *created = !reuse;
        if (reuse)
            return target.mTexture;

        unsigned levels = 1;
        if (mipmapped)
            while ((std::max(width, height) >> levels) > 0)
                ++levels;

        MTLTextureDescriptor* descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                              width:width
                                                                                             height:height
                                                                                          mipmapped:NO];
        descriptor.mipmapLevelCount = levels;
        descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        descriptor.storageMode = MTLStorageModePrivate;

        target.mSource = &attachment;
        target.mTexture = [mDevice newTextureWithDescriptor:descriptor];
        target.mTexture.label = @"Render target";
        return target.mTexture;
    }

    void TextureCache::flushMipmapGeneration()
    {
        if (mPendingMipmaps.empty())
            return;

        id<MTLCommandBuffer> commandBuffer = [mQueue commandBuffer];
        commandBuffer.label = @"Mipmap generation";
        id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
        for (id<MTLTexture> texture : mPendingMipmaps)
            [blit generateMipmapsForTexture:texture];
        [blit endEncoding];
        [commandBuffer commit];

        mPendingMipmaps.clear();
    }

    void TextureCache::collectGarbage()
    {
        // Scanning every texture each frame costs time in proportion to the loaded textures, so each frame scans a
        // slice. Render targets are few.
        sweepBuckets(
            mTextures, mTextureSweepCursor, 32, [](const auto& item) { return item.second.mSource.get() == nullptr; },
            mTextureSweepScratch);
        std::erase_if(mRenderTargets, [](const auto& item) { return item.second.mSource.get() == nullptr; });
    }
}
