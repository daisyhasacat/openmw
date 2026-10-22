#include <components/metal/readback.hpp>

#include <array>

#include <gtest/gtest.h>

namespace
{
    TEST(MetalReadbackTest, reads_only_updated_map_cell_at_its_texture_offset)
    {
        const osg::ref_ptr<osg::Viewport> viewport = new osg::Viewport(200, 300, 24, 24);
        const auto region = Metal::getReadbackRegion(4096, 2048, viewport.get());
        ASSERT_TRUE(region);
        EXPECT_EQ(region->mX, 200u);
        EXPECT_EQ(region->mY, 300u);
        EXPECT_EQ(region->mWidth, 24u);
        EXPECT_EQ(region->mHeight, 24u);
        // The readback fits when GlobalMap places it back into the overlay at the viewport offset.
        EXPECT_LE(region->mX + region->mWidth, 4096u);
        EXPECT_LE(region->mY + region->mHeight, 2048u);
    }

    TEST(MetalReadbackTest, reads_full_texture_without_a_viewport)
    {
        const auto region = Metal::getReadbackRegion(512, 256, nullptr);
        ASSERT_TRUE(region);
        EXPECT_EQ(region->mX, 0u);
        EXPECT_EQ(region->mY, 0u);
        EXPECT_EQ(region->mWidth, 512u);
        EXPECT_EQ(region->mHeight, 256u);
    }

    TEST(MetalReadbackTest, rejects_empty_or_out_of_bounds_viewports)
    {
        const std::array<std::array<int, 4>, 4> rectangles{
            { { 0, 0, 0, 24 }, { -1, 0, 24, 24 }, { 500, 0, 24, 24 }, { 0, 250, 24, 24 } }
        };
        for (const auto& r : rectangles)
        {
            const osg::ref_ptr<osg::Viewport> viewport = new osg::Viewport(r[0], r[1], r[2], r[3]);
            EXPECT_FALSE(Metal::getReadbackRegion(512, 256, viewport.get()));
        }
    }
}
