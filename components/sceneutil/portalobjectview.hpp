#ifndef OPENMW_COMPONENTS_SCENEUTIL_PORTALOBJECTVIEW_H
#define OPENMW_COMPONENTS_SCENEUTIL_PORTALOBJECTVIEW_H

#include <osg/Node>
#include <osg/NodeVisitor>
#include <osg/observer_ptr>

namespace SceneUtil
{
    // Share the authoritative animated node in another render space without
    // parenting it twice or advancing its controllers again during updates.
    class PortalObjectView : public osg::Node
    {
    public:
        explicit PortalObjectView(osg::Node* object)
            : mObject(object)
        {
            setCullingActive(false);
        }
        void traverse(osg::NodeVisitor& visitor) override
        {
            if (visitor.getVisitorType() != osg::NodeVisitor::CULL_VISITOR)
                return;
            osg::ref_ptr<osg::Node> object;
            if (mObject.lock(object))
                object->accept(visitor);
        }

    private:
        osg::observer_ptr<osg::Node> mObject;
    };
}

#endif
