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

        /// The Metal texture that texture is rendered into, created on first use. From then on getTexture returns it.
        id<MTLTexture> getRenderTarget(const osg::Texture& texture, unsigned width, unsigned height, bool mipmapped);

        /// Opaque black, to sample in place of a missing texture.
        id<MTLTexture> getFallbackTexture() const { return mFallbackTexture; }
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
            osg::observer_ptr<const osg::Texture> mSource;
            id<MTLTexture> mTexture = nil;
        };

        using SamplerKey = std::tuple<int, int, int, int, int, int>;

        id<MTLTexture> upload(const osg::Image& image, bool generateMipmaps);

        id<MTLDevice> mDevice;
        id<MTLCommandQueue> mQueue;
        std::vector<id<MTLTexture>> mPendingMipmaps;
        id<MTLTexture> mFallbackTexture;
        id<MTLSamplerState> mFallbackSampler;
        std::unordered_map<const osg::Texture*, Entry> mTextures;
        std::unordered_map<const osg::Texture*, RenderTarget> mRenderTargets;
        std::map<SamplerKey, id<MTLSamplerState>> mSamplers;
    };
}

#endif
