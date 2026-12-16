#ifndef OPENMW_COMPONENTS_METAL_TEXTURECACHE_H
#define OPENMW_COMPONENTS_METAL_TEXTURECACHE_H

#import <Metal/Metal.h>

#include <map>
#include <tuple>
#include <unordered_map>
#include <vector>

#include <osg/observer_ptr>

namespace osg
{
    class Image;
    class Object;
    class Texture;
}

namespace Metal
{
    /// Uploads the images of OSG textures to Metal textures, and keeps them while the OSG texture is alive and its
    /// image is unchanged.
    class TextureCache
    {
    public:
        TextureCache(id<MTLDevice> device, id<MTLCommandQueue> queue);

        /// Returns nil when the texture has no image to upload, such as a render target, or its format is unsupported.
        id<MTLTexture> getTexture(osg::Texture& texture);

        id<MTLSamplerState> getSampler(const osg::Texture& texture);

        /// The Metal texture that a render-to-texture attachment (an osg::Texture or osg::Image) is rendered into,
        /// created on first use or when its size changes, in which case created is set. Once a texture has a render
        /// target, getTexture returns it.
        id<MTLTexture> getRenderTarget(const osg::Object& attachment, unsigned width, unsigned height, bool mipmapped,
            bool* created = nullptr, MTLPixelFormat format = MTLPixelFormatRGBA8Unorm);

        /// Opaque black, to sample in place of a missing texture.
        id<MTLTexture> getFallbackTexture() const { return mFallbackTexture; }
        /// The same, for 1D and 3D textures as well.
        id<MTLTexture> getFallbackTexture(MTLTextureType type);
        id<MTLSamplerState> getFallbackSampler() const { return mFallbackSampler; }

        std::size_t getNumTextures() const { return mTextures.size(); }

        /// Drops textures whose OSG texture has been deleted.
        void collectGarbage();

        /// Submits mipmap generation for textures uploaded since the last call. Must be called before the command
        /// buffer that samples them is committed.
        void flushMipmapGeneration();

    private:
        struct Entry
        {
            osg::observer_ptr<osg::Texture> mSource;
            const osg::Image* mImage = nullptr;
            unsigned mModifiedCount = 0;
            id<MTLTexture> mTexture = nil;
        };

        struct RenderTarget
        {
            osg::observer_ptr<const osg::Object> mSource;
            id<MTLTexture> mTexture = nil;
        };

        using SamplerKey = std::tuple<int, int, int, int, int, int>;

        id<MTLTexture> upload(const osg::Image& image, bool generateMipmaps);
        /// 1D and 3D images, such as post-processing lookup tables, without mipmaps or compression
        id<MTLTexture> uploadVolume(const osg::Image& image, MTLTextureType type);

        id<MTLDevice> mDevice;
        id<MTLCommandQueue> mQueue;
        std::vector<id<MTLTexture>> mPendingMipmaps;
        id<MTLTexture> mFallbackTexture;
        std::map<MTLTextureType, id<MTLTexture>> mTypedFallbackTextures;
        id<MTLSamplerState> mFallbackSampler;
        std::unordered_map<const osg::Texture*, Entry> mTextures;
        std::unordered_map<const osg::Object*, RenderTarget> mRenderTargets;
        std::size_t mTextureSweepCursor = 0;
        std::vector<const osg::Texture*> mTextureSweepScratch;
        std::map<SamplerKey, id<MTLSamplerState>> mSamplers;
    };
}

#endif
