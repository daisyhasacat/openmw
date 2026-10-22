#ifndef OPENMW_MWRENDER_PORTAL_H
#define OPENMW_MWRENDER_PORTAL_H

#include <osg/Group>
#include <osg/Matrix>
#include <osg/Switch>
#include <osg/Vec2>
#include <osg/Vec3>
#include <map>
#include <string>
#include <optional>
#include <set>
#include <functional>
#include <vector>
#include <memory>
#include <osg/FrameStamp>

namespace MWWorld
{
    class CellStore;
    class Ptr;
}

namespace Resource
{
    class ResourceSystem;
}
namespace Terrain
{
    class Storage;
}

namespace MWRender
{
    // A portal is a one-sided, upright opening. Yaw follows the Lua object convention.
    struct PortalDefinition
    {
        osg::Vec3f mPosition;
        osg::Vec3f mDestination;
        float mYaw = 0;
        float mDestinationYaw = 0;
        osg::Vec2f mSize;
        bool mWalkThrough = false;
        bool mContinuous = false;
        // Optional triangle aperture in entrance-local X/Z coordinates.
        std::vector<osg::Vec2f> mTriangles;
        void validate() const;
    };

    class Portals
    {
    public:
        Portals(osg::Group* scene, Resource::ResourceSystem* resources, Terrain::Storage* terrainStorage);
        ~Portals();
        void set(const std::string& id, const PortalDefinition& definition, MWWorld::CellStore* cell,
            MWWorld::CellStore* destinationCell);
        // Capture an upright object's frontmost planar mesh face and its world frame.
        void bindSurface(PortalDefinition& definition, const MWWorld::Ptr& object, float yawOffset = 0);
        void remove(const std::string& id);
        void addCell(const MWWorld::CellStore* cell);
        void removeCell(const MWWorld::CellStore* cell);
        void clear();
        void updateVisibility(const MWWorld::CellStore* playerCell, float duration, osg::FrameStamp* frameStamp,
            float nightEyeFactor);
        struct Crossing
        {
            MWWorld::CellStore* mCell;
            osg::Vec3f mPosition;
            float mYaw;
            osg::Matrix mTransform;
        };
        std::optional<Crossing> cross(const MWWorld::CellStore* cell, const osg::Vec3f& from,
            const osg::Vec3f& to, float height) const;
        // Same-cell movement, without an exit push, cooldown, or teleport event.
        // A rejected body fit returns the original position and an identity transform.
        struct ContinuousMovement
        {
            osg::Vec3f mPosition;
            float mYaw = 0;
            osg::Matrix mTransform;
            bool mCrossed = false;
            bool mBlocked = false;
            std::vector<osg::Vec3f> mExitSweep;
            std::vector<osg::Vec3f> mExitStart;
        };
        std::optional<ContinuousMovement> crossContinuous(const MWWorld::CellStore* cell, const osg::Vec3f& from,
            const osg::Vec3f& to, const osg::Vec3f& centerOffset, const osg::Vec3f& halfExtents,
            bool cylindrical = false, float boundsYaw = 0) const;
        struct Destination
        {
            const MWWorld::CellStore* mSource;
            MWWorld::CellStore* mCell;
            osg::Vec3f mPosition;
        };
        std::vector<Destination> destinations() const;
        bool hasContinuousPortals() const;
        std::optional<osg::Matrixd> cameraTransform(const MWWorld::CellStore* cell,
            const osg::Vec3f& owner, const osg::Vec3f& eye, MWWorld::CellStore** eyeCell = nullptr,
            float* crossing = nullptr) const;
        double cameraHeightBlend(const MWWorld::CellStore* cell, const osg::Vec3f& owner,
            const osg::Vec3f& eye, double approachDistance) const;
        void setCameraCell(const MWWorld::CellStore* cell);

    private:
        struct Entry
        {
            osg::ref_ptr<osg::Group> mSurface;
            osg::ref_ptr<osg::Switch> mDestinationView;
            osg::ref_ptr<osg::Group> mDestinationBodies;
            MWWorld::CellStore* mCell;
            MWWorld::CellStore* mDestinationCell;
            PortalDefinition mDefinition;
            std::function<void(float, osg::FrameStamp*, float)> mUpdateDestination;
        };
        osg::Group* mScene;
        Resource::ResourceSystem* mResources;
        Terrain::Storage* mTerrainStorage;
        std::set<const MWWorld::CellStore*> mActiveCells;
        bool isVisible(const MWWorld::CellStore* cell, const MWWorld::CellStore* playerCell) const;
        std::map<std::string, Entry> mEntries;
        struct Straddler;
        std::vector<std::unique_ptr<Straddler>> mStraddlers;
        void updateStraddlers(const MWWorld::CellStore* cell);
        void clearStraddlers();
        const Entry* continuousExit(const Entry& entry) const;
    };
}
#endif
