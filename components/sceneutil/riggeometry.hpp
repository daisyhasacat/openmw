#ifndef OPENMW_COMPONENTS_NIFOSG_RIGGEOMETRY_H
#define OPENMW_COMPONENTS_NIFOSG_RIGGEOMETRY_H

#include <osg/Geometry>
#include <osg/Matrixf>

#include <memory>
#include <mutex>
#include <string_view>
#include <vector>

namespace SceneUtil
{
    class Skeleton;
    class Bone;

    // TODO: This class has a lot of issues.
    // - We require too many workarounds to ensure safety.
    // - mSourceGeometry should be const, but can not be const because of a use case in shadervisitor.cpp.
    // - We create useless mGeometry clones in template RigGeometries.
    // - We do not support compileGLObjects.
    // - We duplicate some code in MorphGeometry.

    /// @brief Mesh skinning implementation.
    /// @note A RigGeometry may be attached directly to a Skeleton, or somewhere below a Skeleton.
    /// Note though that the RigGeometry ignores any transforms below the Skeleton, so the attachment point is not that
    /// important.
    /// @note The internal Geometry used for rendering is double buffered, this allows updates to be done in a thread
    /// safe way while not compromising rendering performance. This is crucial when using osg's default threading model
    /// of DrawThreadPerContext.
    class RigGeometry : public osg::Drawable
    {
    public:
        RigGeometry();
        RigGeometry(const RigGeometry& copy, const osg::CopyOp& copyop);

        META_Object(SceneUtil, RigGeometry)

        // Currently empty as this is difficult to implement. Technically we would need to compile both internal
        // geometries in separate frames but this method is only called once. Alternatively we could compile just the
        // static parts of the model.
        void compileGLObjects(osg::RenderInfo& renderInfo) const override {}

        struct BoneInfo
        {
            std::string mName;
            osg::BoundingSpheref mBoundSphere;
            osg::Matrixf mInvBindMatrix;
        };

        using BoneWeight = std::pair<size_t, float>;
        using BoneWeights = std::vector<BoneWeight>;

        void setBoneInfo(std::vector<BoneInfo>&& bones);
        // Convert influences in bone and weight list per vertex format
        void setInfluences(const std::vector<BoneWeights>& influences);

        /// Initialize this geometry from the source geometry.
        /// @note The source geometry will not be modified.
        void setSourceGeometry(osg::ref_ptr<osg::Geometry> sourceGeom);

        void setTransform(osg::Matrixf&& transform);

        void setRootBone(std::string_view name);

        osg::ref_ptr<osg::Geometry> getSourceGeometry() const;

        /// What a renderer needs to skin a RigGeometry's vertices itself. With GPU skinning on, the geometry the cull
        /// traversal emits carries this as its user data, and its own vertex, normal and tangent arrays are not
        /// updated.
        struct GpuSkinning : osg::Referenced
        {
            // The source geometry's arrays; the tangents are texture coordinate set 7, if any.
            osg::ref_ptr<const osg::Array> mPositions;
            osg::ref_ptr<const osg::Array> mNormals;
            osg::ref_ptr<const osg::Array> mTangents;
            // Per vertex, an osg::Vec4usArray of up to four palette indices, and an osg::Vec4Array of their weights.
            // A vertex without influences has index 0xffff first and keeps its source position.
            osg::ref_ptr<const osg::Array> mBoneIndices;
            osg::ref_ptr<const osg::Array> mBoneWeights;
            // For the frame the geometry was emitted in: [0] the transform applied after blending the bones, and
            // [1 + i] bone i's skinning matrix, or zero when the bone is missing. A vertex is
            // (sum of weight * vertex * palette[index]) * palette[0], with osg's row vector convention.
            std::vector<osg::Matrixf> mPalette;
        };

        /// Lets a renderer skin on the GPU, see GpuSkinning. Rigs with more than four influences on a vertex are still
        /// skinned on the CPU. Off by default.
        static void setGpuSkinning(bool enabled);
        static const GpuSkinning* getGpuSkinning(const osg::Geometry& geometry);

        void accept(osg::NodeVisitor& nv) override;
        bool supports(const osg::PrimitiveFunctor&) const override { return true; }
        void accept(osg::PrimitiveFunctor&) const override;

        struct CopyBoundingBoxCallback : osg::Drawable::ComputeBoundingBoxCallback
        {
            osg::BoundingBox boundingBox;

            osg::BoundingBox computeBound(const osg::Drawable&) const override { return boundingBox; }
        };

        struct CopyBoundingSphereCallback : osg::Node::ComputeBoundingSphereCallback
        {
            osg::BoundingSphere boundingSphere;

            osg::BoundingSphere computeBound(const osg::Node&) const override { return boundingSphere; }
        };

    private:
        void cull(osg::NodeVisitor* nv);
        void updateBounds(osg::NodeVisitor* nv);

        osg::ref_ptr<osg::Geometry> mGeometry[2];
        osg::Geometry* getGeometry(unsigned int frame) const;

        osg::ref_ptr<GpuSkinning> mGpuSkinning[2];
        // Whether mGeometry[i]'s vertices are up to date, when it is skinned on the GPU
        mutable bool mCpuSkinned[2]{ true, true };
        bool prepareGpuSkinning();
        void computePalette(std::vector<osg::Matrixf>& palette) const;
        void skinOnCpu(osg::Geometry& geom, const std::vector<osg::Matrixf>& palette) const;

        osg::ref_ptr<osg::Geometry> mSourceGeometry;
        osg::ref_ptr<const osg::Vec4Array> mSourceTangents;
        Skeleton* mSkeleton{ nullptr };

        osg::ref_ptr<osg::RefMatrix> mSkinToSkelMatrix;

        using VertexList = std::vector<unsigned short>;
        struct InfluenceData
        {
            std::vector<BoneInfo> mBones;
            std::vector<std::pair<BoneWeights, VertexList>> mInfluences;
            osg::Matrixf mTransform;
            std::string mRootBone;
            std::size_t mNumVertices = 0;
            // Per-vertex influences for GpuSkinning, made on first use
            std::once_flag mGpuOnce;
            osg::ref_ptr<osg::Array> mGpuBoneIndices;
            osg::ref_ptr<osg::Array> mGpuBoneWeights;
        };
        std::shared_ptr<InfluenceData> mData;
        std::vector<Bone*> mNodes;

        unsigned int mLastFrameNumber{ 0 };
        bool mBoundsFirstFrame{ true };

        bool initFromParentSkeleton(osg::NodeVisitor* nv);

        void updateSkinToSkelMatrix(const osg::NodePath& nodePath);
    };

}

#endif
