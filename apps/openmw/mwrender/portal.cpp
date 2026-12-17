#include "portal.hpp"
#include "../mwbase/environment.hpp"
#include "../mwbase/world.hpp"
#include "../mwworld/cellstore.hpp"
#include "../mwworld/class.hpp"
#include "../mwworld/timestamp.hpp"
#include "../mwworld/weather.hpp"
#include "../mwworld/worldmodel.hpp"
#include "animation.hpp"
#include "camera.hpp"
#include "fogmanager.hpp"
#include "renderingmanager.hpp"
#include "sky.hpp"
#include "vismask.hpp"
#include <algorithm>
#include <components/debug/debuglog.hpp>
#include <components/esm3/loadligh.hpp>
#include <components/esm4/loadligh.hpp>
#include <components/misc/resourcehelpers.hpp>
#include <components/resource/resourcesystem.hpp>
#include <components/resource/scenemanager.hpp>
#include <components/sceneutil/cullsafeboundsvisitor.hpp>
#include <components/sceneutil/lightcommon.hpp>
#include <components/sceneutil/lightmanager.hpp>
#include <components/sceneutil/lightutil.hpp>
#include <components/sceneutil/positionattitudetransform.hpp>
#include <components/sceneutil/stateupdater.hpp>
#include <components/settings/values.hpp>
#include <components/shader/shadermanager.hpp>
#include <components/terrain/terraingrid.hpp>
#include <memory>
#include <osgUtil/UpdateVisitor>

#include <components/sceneutil/depth.hpp>
#include <components/sceneutil/portalmath.hpp>
#include <components/sceneutil/portalobjectview.hpp>
#include <components/sceneutil/rtt.hpp>
#include <components/sceneutil/shadow.hpp>
#include <components/sceneutil/skeleton.hpp>
#include <components/sceneutil/statesetupdater.hpp>
#include <components/stereo/multiview.hpp>

#include <cmath>
#include <osg/Camera>
#include <osg/ClipNode>
#include <osg/Geode>
#include <osg/Geometry>
#include <osg/MatrixTransform>
#include <osg/Program>
#include <osg/Shader>
#include <osg/Texture>
#include <osg/TriangleFunctor>
#include <osg/observer_ptr>
#include <osgUtil/CullVisitor>
#include <stdexcept>

namespace MWRender
{
    namespace
    {
        // Do not make the scene a child: that creates an ownership cycle and also causes
        // update visitors to update every actor once for each portal.
        class PortalScene : public osg::Node
        {
        public:
            explicit PortalScene(osg::Group* scene, bool isolateLighting = false)
                : mScene(scene)
                , mIsolateLighting(isolateLighting)
            {
                setCullingActive(false);
            }
            void traverse(osg::NodeVisitor& nv) override
            {
                if (nv.getVisitorType() == osg::NodeVisitor::CULL_VISITOR)
                {
                    osg::ref_ptr<osg::Group> scene;
                    if (mScene.lock(scene))
                    {
                        // LightListCallback searches the node path for its light manager.
                        // Do not let a destination model bind to the entrance's manager.
                        struct RestorePath
                        {
                            osg::NodeVisitor& mVisitor;
                            osg::NodePath mPath;
                            bool mIsolated;
                            ~RestorePath()
                            {
                                if (mIsolated)
                                    mVisitor.getNodePath().swap(mPath);
                            }
                        } restore{ nv, {}, mIsolateLighting };
                        if (mIsolateLighting)
                            nv.getNodePath().swap(restore.mPath);
                        scene->accept(nv);
                    }
                }
            }

        private:
            osg::observer_ptr<osg::Group> mScene;
            bool mIsolateLighting;
        };

        // ClipNode registers positioned planes for the entire render stage.
        // Multiple bodies/halves using the same slot then overwrite one another.
        // Apply an eye-space plane as draw state instead, scoped to each half.
        class PortalClipPlane : public osg::ClipPlane
        {
        public:
            explicit PortalClipPlane(const osg::Plane& plane)
                : osg::ClipPlane(2, plane)
            {
            }
            void apply(osg::State& state) const override
            {
                const osg::Matrix modelView = state.getModelViewMatrix();
                state.applyModelViewMatrix(osg::Matrix::identity());
                osg::ClipPlane::apply(state);
                state.applyModelViewMatrix(modelView);
            }
        };

        class PortalBodyClip : public osg::NodeCallback
        {
        public:
            explicit PortalBodyClip(const osg::Plane& plane)
                : mPlane(plane)
            {
            }
            void operator()(osg::Node* node, osg::NodeVisitor* visitor) override
            {
                auto* cull = dynamic_cast<osgUtil::CullVisitor*>(visitor);
                if (!cull)
                {
                    traverse(node, visitor);
                    return;
                }
                osg::Plane eyePlane = mPlane;
                eyePlane.transform(*cull->getModelViewMatrix());
                osg::ref_ptr<osg::StateSet> state = new osg::StateSet;
                state->setAttributeAndModes(
                    new PortalClipPlane(eyePlane), osg::StateAttribute::ON | osg::StateAttribute::OVERRIDE);
                state->addUniform(new osg::Uniform("metalPortalBodyPlane", osg::Vec4f(eyePlane.asVec4())));
                cull->pushStateSet(state);
                traverse(node, visitor);
                cull->popStateSet();
            }

        private:
            osg::Plane mPlane;
        };

        struct FaceTriangles
        {
            osg::Matrix mTransform;
            std::vector<osg::Vec3f>* mVertices = nullptr;
            void operator()(const osg::Vec3f& a, const osg::Vec3f& b, const osg::Vec3f& c, bool = false)
            {
                for (const auto& v : { a, b, c })
                    mVertices->push_back(v * mTransform);
            }
        };

        class FaceVisitor : public osg::NodeVisitor
        {
        public:
            explicit FaceVisitor(const osg::Matrix& transform)
                : osg::NodeVisitor(TRAVERSE_ALL_CHILDREN)
                , mTransform(transform)
            {
            }
            void apply(osg::Drawable& drawable) override
            {
                osg::TriangleFunctor<FaceTriangles> triangles;
                triangles.mTransform = osg::computeLocalToWorld(getNodePath()) * mTransform;
                triangles.mVertices = &mVertices;
                drawable.accept(triangles);
            }
            osg::Matrix mTransform;
            std::vector<osg::Vec3f> mVertices;
        };

        osg::Vec4f cellColor(unsigned int color)
        {
            return osg::Vec4f((color & 255) / 255.f, ((color >> 8) & 255) / 255.f, ((color >> 16) & 255) / 255.f, 1);
        }

        template <class T>
        T previewColor(const MWWorld::TimeOfDayInterpolator<T>& palette, float hour)
        {
            // Smooth day/night preview independent of whether the player's own sky is enabled.
            const T values[] = { palette.getNightValue(), palette.getSunriseValue(), palette.getDayValue(),
                palette.getSunsetValue(), palette.getNightValue() };
            const float phase = std::clamp(hour / 6.f, 0.f, 3.99999f);
            const int index = static_cast<int>(phase);
            const float fraction = phase - index;
            const float blend = fraction * fraction * (3 - 2 * fraction);
            return values[index] * (1 - blend) + values[index + 1] * blend;
        }

        class PortalSkyTexture : public SceneUtil::StateSetUpdater
        {
        public:
            PortalSkyTexture(SceneUtil::RTTNode* sky, int unit)
                : mSky(sky)
                , mUnit(unit)
            {
            }
            void setDefaults(osg::StateSet* state) override { state->addUniform(new osg::Uniform("sky", mUnit)); }
            void apply(osg::StateSet* state, osg::NodeVisitor* visitor) override
            {
                auto* cv = static_cast<osgUtil::CullVisitor*>(visitor);
                mSky->getCamera(cv)->setClearColor(cv->getCurrentCamera()->getClearColor());
                mSky->cull(cv);
                state->setTextureAttributeAndModes(mUnit, mSky->getColorTexture(cv),
                    osg::StateAttribute::ON | osg::StateAttribute::OVERRIDE | osg::StateAttribute::PROTECTED);
            }

        private:
            osg::ref_ptr<SceneUtil::RTTNode> mSky;
            int mUnit;
        };

        // Unloaded cells must not be inserted into the active world's graph: interior
        // coordinates overlap, and loading physics/scripts would change gameplay.
        struct DestinationScene
        {
            osg::ref_ptr<SceneUtil::LightManager> mRoot;
            osg::ref_ptr<SceneUtil::StateUpdater> mState = new SceneUtil::StateUpdater;
            std::shared_ptr<SceneUtil::Light> mSun = std::make_shared<SceneUtil::Light>();
            osg::ref_ptr<osg::Camera> mSkyCamera = new osg::Camera;
            std::unique_ptr<SkyManager> mSky;
            MWWorld::MoonModel mMasser{ "Masser" };
            MWWorld::MoonModel mSecunda{ "Secunda" };
            const MWWorld::Cell* mCell;
            osg::Vec4f mBackgroundColor;
            osg::Vec4f mFogRange;
            osg::ref_ptr<osg::Switch> mView = new osg::Switch;
            std::unique_ptr<Terrain::TerrainGrid> mTerrain;
            std::vector<MWWorld::CellStore*> mStores;
            osg::ref_ptr<osg::Group> mActors = new osg::Group;
            osg::ref_ptr<osg::Group> mBodies = new osg::Group;
            // Every non-actor object, disabled ones too: scripts enable and disable them after the preview is
            // built (a lit brazier swapped for an unlit one), and update() follows that state.
            std::vector<std::pair<MWWorld::ConstPtr, osg::ref_ptr<osg::Node>>> mObjects;

            static bool shown(const MWWorld::ConstPtr& ptr)
            {
                return ptr.getRefData().isEnabled() && ptr.getCellRef().getCount() > 0 && !ptr.mRef->isDeleted();
            }

            DestinationScene(MWWorld::CellStore& cell, Resource::ResourceSystem* resources, Terrain::Storage* storage,
                osg::Group* liveScene)
                : mCell(cell.getCell())
            {
                mRoot = new SceneUtil::LightManager(
                    SceneUtil::LightSettings{
                        .mClusteredLighting = Settings::shaders().mClusteredLighting,
                        .mMaxLights = Settings::shaders().mMaxLights,
                        .mMaximumLightDistance = Settings::shaders().mMaximumLightDistance,
                        .mLightFadeStart = Settings::shaders().mLightFadeStart,
                        .mLightRadiusMultiplier = Settings::shaders().mLightRadiusMultiplier,
                    },
                    resources);
                mRoot->setLightingMask(Mask_Lighting);
                mRoot->setSunlight(mSun);
                // Cull-only views deliberately have no update-time child bounds.
                // Their containers must reach the shared actor's own cull traversal.
                mActors->setCullingActive(false);
                mRoot->addChild(mActors);
                mBodies->setCullingActive(false);
                mRoot->addChild(mBodies);
                mView->addChild(new PortalScene(liveScene), false);
                mView->addChild(mRoot, true);
                // Use the same shader uniforms and double-buffered state as the live scene.
                mRoot->addUpdateCallback(mState);
                if (cell.isExterior() || cell.getCell()->isQuasiExterior())
                {
                    osg::ref_ptr<osg::Group> skyRoot = new osg::Group;
                    // The exit clip plane applies to geometry, never to the camera-relative sky.
                    skyRoot->getOrCreateStateSet()->setMode(GL_CLIP_PLANE0,
                        osg::StateAttribute::OFF | osg::StateAttribute::OVERRIDE | osg::StateAttribute::PROTECTED);
                    mRoot->addChild(skyRoot);
                    mSky = std::make_unique<SkyManager>(
                        skyRoot, skyRoot, mSkyCamera, resources->getSceneManager(), Settings::fog().mSkyBlending);
                    if (auto* sky = mSky->getSkyRTT())
                    {
                        const int skyUnit = resources->getSceneManager()->getShaderManager().reserveGlobalTextureUnits(
                            Shader::ShaderManager::Slot::SkyTexture);
                        mRoot->addCullCallback(new PortalSkyTexture(sky, skyUnit));
                    }
                    mSky->setEnabled(true);
                    mSky->setSunglare(false);
                }

                auto addCell = [&](MWWorld::CellStore& store) {
                    mStores.push_back(&store);
                    store.load();
                    store.forEachConst([&](const MWWorld::ConstPtr& ptr) {
                        if (ptr.getClass().isActor())
                            return true;
                        const auto model = ptr.getClass().getModel(ptr);
                        const bool isLight
                            = ptr.getType() == ESM::Light::sRecordId || ptr.getType() == ESM4::Light::sRecordId;
                        if (model.empty() && !isLight)
                            return true;
                        try
                        {
                            osg::ref_ptr<SceneUtil::PositionAttitudeTransform> transform
                                = new SceneUtil::PositionAttitudeTransform;
                            const auto& pos = ptr.getRefData().getPosition();
                            transform->setPosition(pos.asVec3());
                            transform->setAttitude(osg::Quat(pos.rot[0], osg::Vec3f(-1, 0, 0))
                                * osg::Quat(pos.rot[1], osg::Vec3f(0, -1, 0))
                                * osg::Quat(pos.rot[2], osg::Vec3f(0, 0, -1)));
                            const float scale = ptr.getCellRef().getScale();
                            transform->setScale(osg::Vec3f(scale, scale, scale));
                            transform->addCullCallback(new SceneUtil::LightListCallback);
                            if (!model.empty())
                                transform->addChild(resources->getSceneManager()->getInstance(
                                    Misc::ResourceHelpers::correctMeshPath(VFS::Path::Normalized(model))));
                            if (ptr.getType() == ESM::Light::sRecordId)
                                SceneUtil::addLight(transform, SceneUtil::LightCommon(*ptr.get<ESM::Light>()->mBase),
                                    Mask_Lighting, cell.isExterior());
                            else if (ptr.getType() == ESM4::Light::sRecordId)
                                SceneUtil::addLight(transform, SceneUtil::LightCommon(*ptr.get<ESM4::Light>()->mBase),
                                    Mask_Lighting, cell.isExterior());
                            transform->setNodeMask(shown(ptr) ? ~0u : 0u);
                            mRoot->addChild(transform);
                            mObjects.emplace_back(ptr, transform);
                        }
                        catch (const std::exception& e)
                        {
                            Log(Debug::Warning) << "Portal preview mesh " << model << ": " << e.what();
                        }
                        return true;
                    });
                };
                if (cell.isExterior())
                {
                    const auto location = cell.getCell()->getExteriorCellLocation();
                    mTerrain = std::make_unique<Terrain::TerrainGrid>(
                        mRoot, mRoot, resources, storage, Mask_Terrain, location.mWorldspace, 0, Mask_PreCompile, 0);
                    for (int y = location.mY - 1; y <= location.mY + 1; ++y)
                        for (int x = location.mX - 1; x <= location.mX + 1; ++x)
                        {
                            auto& neighbour = MWBase::Environment::get().getWorldModel()->getExterior(
                                ESM::ExteriorCellLocation(x, y, location.mWorldspace));
                            addCell(neighbour);
                            mTerrain->loadCell(x, y);
                        }
                }
                else
                    addCell(cell);
            }

            void update(float duration, osg::FrameStamp* frameStamp, float nightEyeFactor)
            {
                const auto world = MWBase::Environment::get().getWorld();
                // A hidden node is not updated, so a disabled light also stops lighting the preview.
                for (const auto& [ptr, node] : mObjects)
                    node->setNodeMask(shown(ptr) ? ~0u : 0u);
                mActors->removeChildren(0, mActors->getNumChildren());
                for (const auto* store : mStores)
                    store->forEachConst([&](const MWWorld::ConstPtr& ptr) {
                        if (!ptr.getClass().isActor() || !ptr.getRefData().isEnabled()
                            || ptr.getCellRef().getCount() == 0)
                            return true;
                        auto* node = const_cast<SceneUtil::PositionAttitudeTransform*>(ptr.getRefData().getBaseNode());
                        if (node)
                        {
                            osg::Node* visual = node;
                            if (node->getNumParents() == 1 && node->getParent(0)->getName() == "Portal body source")
                                visual = node->getParent(0);
                            mActors->addChild(new SceneUtil::PortalObjectView(visual));
                        }
                        return true;
                    });
                const auto time = world->getTimeStamp();
                FogManager fog;
                if (mSky)
                {
                    const auto& weather = *world->getCurrentWeather();
                    const auto* next = world->getNextWeather();
                    const float transition = next ? world->getWeatherTransition() : 0;
                    auto sample = [&](auto member) {
                        auto value = previewColor(weather.*member, time.getHour());
                        return next
                            ? value * (1 - transition) + previewColor(next->*member, time.getHour()) * transition
                            : value;
                    };
                    WeatherResult result{};
                    result.mSkyColor = sample(&MWWorld::Weather::mSkyColor);
                    result.mFogColor = sample(&MWWorld::Weather::mFogColor);
                    result.mAmbientColor = sample(&MWWorld::Weather::mAmbientColor);
                    result.mSunColor = sample(&MWWorld::Weather::mSunColor);
                    result.mFogDepth = sample(&MWWorld::Weather::mLandFogDepth);
                    result.mCloudTexture = weather.mCloudTexture;
                    result.mNextCloudTexture = next ? next->mCloudTexture : weather.mCloudTexture;
                    result.mCloudBlendFactor = transition;
                    result.mCloudSpeed = weather.mCloudSpeed;
                    result.mWindSpeed = result.mBaseWindSpeed = result.mCurrentWindSpeed = weather.mWindSpeed;
                    result.mNextWindSpeed = next ? next->mWindSpeed : weather.mWindSpeed;
                    result.mGlareView = weather.mGlareView;
                    const float angle = (time.getHour() - 6) * osg::PI / 12;
                    const osg::Vec3f sunDirection(std::cos(angle), -0.2f, std::sin(angle));
                    result.mNightFade = std::clamp(-sunDirection.z() * 4, 0.f, 1.f);
                    result.mNight = result.mNightFade > 0;
                    result.mSunDiscColor = osg::Vec4f(1, 1, 1, 1);
                    result.mStormDirection = result.mNextStormDirection = MWWorld::Weather::defaultDirection();
                    // No rain particles/audio are spawned in the remote preview.
                    mSky->setWeather(result);
                    mSky->setSunDirection(sunDirection * 1000);
                    if (sunDirection.z() > 0)
                        mSky->sunEnable();
                    else
                        mSky->sunDisable();
                    mSky->setMasserState(mMasser.calculateState(time));
                    mSky->setSecundaState(mSecunda.calculateState(time));
                    mSky->update(duration);
                    mSun->setAmbient(result.mAmbientColor);
                    mSun->setDiffuse(result.mSunColor);
                    mSun->setPosition(osg::Vec4f(sunDirection, 0));
                    fog.configure(Settings::camera().mViewingDistance, result.mFogDepth, 0, weather.mDL.FogFactor,
                        weather.mDL.FogOffset / 100.f, result.mFogColor);
                }
                else
                {
                    osg::Vec4f ambient = cellColor(mCell->getMood().mAmbiantColor);
                    // Match RenderingManager::configureAmbient, including the user's brightness setting.
                    if (!Settings::shaders().mClassicFalloff || Settings::shaders().mClusteredLighting)
                    {
                        const float luminance = 0.2126f * ambient.r() + 0.7152f * ambient.g() + 0.0722f * ambient.b();
                        const float minimum = Settings::shaders().mMinimumInteriorBrightness;
                        if (luminance < minimum)
                        {
                            if (luminance == 0)
                                ambient.set(minimum, minimum, minimum, ambient.a());
                            else
                                ambient *= minimum / luminance;
                        }
                    }
                    mSun->setAmbient(ambient);
                    mSun->setDiffuse(cellColor(mCell->getMood().mDirectionalColor));
                    mSun->setPosition(osg::Vec4f(-1.f, osg::DegreesToRadians(45.f), osg::DegreesToRadians(45.f), 0.f));
                    fog.configure(Settings::camera().mViewingDistance, *mCell);
                }
                // Night Eye affects the viewer, so it applies through portals as in the live scene.
                const osg::Vec4f ambient
                    = mSun->getAmbient() + osg::Vec4f(0.7f, 0.7f, 0.7f, 0.f) * std::max(0.f, nightEyeFactor);
                mState->setAmbientColor(ambient);
                mSun->setAmbient(ambient);
                mSun->setSpecular(mSun->getDiffuse());
                mBackgroundColor = fog.getFogColor(false);
                mState->setFogColor(mBackgroundColor);
                mState->setFogStart(fog.getFogStart(false));
                mState->setFogEnd(fog.getFogEnd(false));
                mFogRange = osg::Vec4f(fog.getFogStart(false), fog.getFogEnd(false), 0, 0);
                // Isolated graphs are not visited by the main scene update. This registers
                // their lights and advances sky/light controllers once before rendering.
                osgUtil::UpdateVisitor visitor;
                visitor.setFrameStamp(frameStamp);
                visitor.setTraversalNumber(frameStamp->getFrameNumber());
                mRoot->accept(visitor);
            }
        };

        class PortalExitClip : public osg::NodeCallback
        {
        public:
            PortalExitClip(const osg::Plane& plane, std::shared_ptr<DestinationScene> destination)
                : mPlane(plane)
                , mDestination(std::move(destination))
            {
            }
            void operator()(osg::Node* node, osg::NodeVisitor* visitor) override
            {
                auto* cull = dynamic_cast<osgUtil::CullVisitor*>(visitor);
                if (!cull)
                {
                    traverse(node, visitor);
                    return;
                }
                osg::Plane plane = mPlane;
                plane.transform(*cull->getModelViewMatrix());
                osg::ref_ptr<osg::StateSet> state = new osg::StateSet;
                state->addUniform(new osg::Uniform("metalPortalExitPlane", osg::Vec4f(plane.asVec4())));
                if (mDestination && mDestination->mView->getValue(1))
                {
                    const auto& sun = *mDestination->mSun;
                    const auto& position = sun.getPosition();
                    osg::Vec3f direction(position.x(), position.y(), position.z());
                    direction = osg::Matrix::transform3x3(direction, *cull->getModelViewMatrix());
                    direction.normalize();
                    state->addUniform(new osg::Uniform("metalPortalSunDirection", osg::Vec4f(direction, 0)));
                    state->addUniform(new osg::Uniform("metalPortalSunDiffuse", sun.getDiffuse()));
                    state->addUniform(new osg::Uniform("metalPortalSunAmbient", sun.getAmbient()));
                    state->addUniform(new osg::Uniform("metalPortalFogColor", mDestination->mBackgroundColor));
                    state->addUniform(new osg::Uniform("metalPortalFogRange", mDestination->mFogRange));
                }
                cull->pushStateSet(state);
                traverse(node, visitor);
                cull->popStateSet();
            }

        private:
            osg::Plane mPlane;
            std::shared_ptr<DestinationScene> mDestination;
        };

        class PortalView : public SceneUtil::RTTNode
        {
        public:
            PortalView(osg::Group* scene, const PortalDefinition& definition,
                std::shared_ptr<DestinationScene> destinationScene)
                : RTTNode(1024, 1024, 0, false, 0, StereoAwareness::Aware, false)
                , mScene(scene)
                , mDestinationScene(std::move(destinationScene))
            {
                const osg::Matrix source = SceneUtil::portalFrame(definition.mPosition, definition.mYaw);
                const osg::Matrix destination
                    = SceneUtil::portalFrame(definition.mDestination, definition.mDestinationYaw);
                mView = SceneUtil::portalViewTransform(source, destination);
                mPlane = SceneUtil::portalExitPlane(destination);
            }

            void setDefaults(osg::Camera* camera) override
            {
                camera->setName("Portal camera");
                camera->setReferenceFrame(osg::Camera::RELATIVE_RF);
                camera->setComputeNearFarMode(osg::CullSettings::DO_NOT_COMPUTE_NEAR_FAR);
                camera->setCullMask(Mask_Scene | Mask_Object | Mask_Static | Mask_Terrain | Mask_Actor | Mask_Player
                    | Mask_Effect | Mask_ParticleSystem | Mask_Sky | Mask_Sun | Mask_Lighting | Mask_Groundcover
                    | Mask_Billboard | Mask_SimpleWater);
                osg::ref_ptr<osg::ClipNode> clip = new osg::ClipNode;
                clip->addClipPlane(new osg::ClipPlane(0, mPlane));
                clip->addChild(new PortalScene(mScene, mDestinationScene != nullptr));
                clip->setCullCallback(new PortalExitClip(mPlane, mDestinationScene));
                camera->addChild(clip);
                SceneUtil::ShadowManager::instance().disableShadowsForStateSet(*camera->getOrCreateStateSet());
            }

            void setParentClearColor(const osg::Vec4f& color) { mParentClearColor = color; }

            void apply(osg::Camera* camera) override
            {
                camera->setViewMatrix(mView);
                // Sky geometry fades into the clear color at the horizon, just as in the main view.
                const bool preview = mDestinationScene && mDestinationScene->mView->getValue(1);
                camera->setClearColor(preview ? mDestinationScene->mBackgroundColor : mParentClearColor);
            }

        private:
            osg::Group* mScene;
            std::shared_ptr<DestinationScene> mDestinationScene;
            osg::Vec4f mParentClearColor;
            osg::Matrix mView;
            osg::Plane mPlane;
        };

        class PortalTexture : public SceneUtil::StateSetUpdater
        {
        public:
            explicit PortalTexture(PortalView* view)
                : mView(view)
            {
            }
            void apply(osg::StateSet* state, osg::NodeVisitor* nv) override
            {
                auto* cv = static_cast<osgUtil::CullVisitor*>(nv);
                mView->setParentClearColor(cv->getCurrentCamera()->getClearColor());
                mView->cull(cv);
                state->setTextureAttributeAndModes(0, mView->getColorTexture(cv), osg::StateAttribute::ON);
            }

        private:
            osg::ref_ptr<PortalView> mView;
        };

        osg::ref_ptr<osg::Group> makeSurface(
            osg::Group* scene, const PortalDefinition& definition, std::shared_ptr<DestinationScene> destinationScene)
        {
            const float w = definition.mSize.x() * 0.5f;
            const float h = definition.mSize.y() * 0.5f;
            const osg::Matrix transform = SceneUtil::portalFrame(definition.mPosition, definition.mYaw);
            osg::ref_ptr<osg::Vec3Array> vertices = new osg::Vec3Array;
            if (definition.mTriangles.empty())
            {
                for (const osg::Vec3f& v :
                    { osg::Vec3f(-w, 0, -h), osg::Vec3f(-w, 0, h), osg::Vec3f(w, 0, h), osg::Vec3f(w, 0, -h) })
                    vertices->push_back(v * transform);
            }
            else
            {
                for (const auto& v : definition.mTriangles)
                    vertices->push_back(osg::Vec3f(v.x(), 0, v.y()) * transform);
            }
            osg::ref_ptr<osg::Geometry> geometry = new osg::Geometry;
            geometry->setCullingActive(false);
            geometry->setVertexArray(vertices);
            geometry->addPrimitiveSet(new osg::DrawArrays(
                definition.mTriangles.empty() ? GL_TRIANGLE_FAN : GL_TRIANGLES, 0, vertices->size()));
            geometry->setUseDisplayList(false);
            geometry->setUseVertexBufferObjects(true);
            osg::ref_ptr<osg::Geode> geode = new osg::Geode;
            geode->setCullingActive(false);
            geode->addDrawable(geometry);
            osg::ref_ptr<osg::Group> surface = new osg::Group;
            surface->setName("World portal");
            surface->setCullingActive(false);
            surface->setNodeMask(Mask_Portal);
            surface->addChild(geode);
            surface->setCullCallback(new PortalTexture(new PortalView(scene, definition, std::move(destinationScene))));
            auto* state = geode->getOrCreateStateSet();
            osg::ref_ptr<osg::Program> program = new osg::Program;
            program->setName("World portal");
            program->addShader(new osg::Shader(osg::Shader::VERTEX, R"(
                #version 120
                varying vec4 portalPosition;
                uniform bool portalReverseZ;
                void main() {
                    gl_Position = gl_ModelViewProjectionMatrix * gl_Vertex;
                    portalPosition = gl_Position;
                }
            )"));
            program->addShader(new osg::Shader(osg::Shader::FRAGMENT, R"(
                #version 120
                uniform sampler2D portalTexture;
                varying vec4 portalPosition;
                void main() {
                    vec2 uv = portalPosition.xy / portalPosition.w * 0.5 + 0.5;
                    gl_FragData[0] = vec4(texture2D(portalTexture, uv).rgb, 1.0);
                }
            )"));
            state->setAttributeAndModes(program, osg::StateAttribute::ON | osg::StateAttribute::OVERRIDE);
            state->addUniform(new osg::Uniform("portalTexture", 0));
            state->setAttributeAndModes(new SceneUtil::AutoDepth, osg::StateAttribute::ON);
            // Keep the opening covered until crossing, even inside the camera's near plane. Clamp per fragment:
            // clamping the vertices instead skews the depth of a whole triangle that reaches behind the eye, so
            // seen from close up and at an angle, the room behind the opening drew over it.
            state->setMode(GL_DEPTH_CLAMP, osg::StateAttribute::ON);
            state->setMode(GL_CULL_FACE, osg::StateAttribute::ON);
            state->setMode(GL_BLEND, osg::StateAttribute::OFF | osg::StateAttribute::OVERRIDE);
            return surface;
        }
    }

    struct Portals::Straddler
    {
        osg::ref_ptr<osg::Node> mObject;
        osg::observer_ptr<osg::Group> mParent;
        osg::ref_ptr<osg::Group> mSource;
        osg::ref_ptr<osg::MatrixTransform> mCopy;
        osg::ref_ptr<osg::Group> mCopyParent;
    };

    void PortalDefinition::validate() const
    {
        for (int i = 0; i < 3; ++i)
            if (!std::isfinite(mPosition[i]) || !std::isfinite(mDestination[i]))
                throw std::invalid_argument("Portal positions must be finite");
        if (!std::isfinite(mYaw) || !std::isfinite(mDestinationYaw))
            throw std::invalid_argument("Portal yaw must be finite");
        if (!std::isfinite(mSize.x()) || !std::isfinite(mSize.y()) || mSize.x() <= 0 || mSize.y() <= 0)
            throw std::invalid_argument("Portal size must be finite and positive");
    }

    Portals::Portals(osg::Group* scene, Resource::ResourceSystem* resources, Terrain::Storage* terrainStorage)
        : mScene(scene)
        , mResources(resources)
        , mTerrainStorage(terrainStorage)
    {
    }
    Portals::~Portals()
    {
        clear();
    }

    void Portals::set(const std::string& id, const PortalDefinition& definition, MWWorld::CellStore* cell,
        MWWorld::CellStore* destinationCell)
    {
        definition.validate();
        if (id.empty())
            throw std::invalid_argument("Portal id must not be empty");
        if (Stereo::getMultiview())
            throw std::runtime_error("World portals do not yet support multiview stereo");
        if (!cell || !destinationCell)
            throw std::runtime_error("World portals require entrance and destination cells");
        if (definition.mContinuous && (cell != destinationCell || !definition.mTriangles.empty()))
            throw std::invalid_argument("Continuous portals currently require rectangular openings in the same cell");
        if (mEntries.find(id) == mEntries.end() && mEntries.size() >= 16)
            throw std::runtime_error("At most 16 world portals may be active");
        std::shared_ptr<DestinationScene> destinationScene;
        if (destinationCell != cell)
            destinationScene
                = std::make_shared<DestinationScene>(*destinationCell, mResources, mTerrainStorage, mScene);
        auto surface
            = makeSurface(destinationScene ? destinationScene->mView.get() : mScene, definition, destinationScene);
        const auto* playerCell = MWBase::Environment::get().getWorld()->getPlayerPtr().getCell();
        surface->setNodeMask(isVisible(cell, playerCell) ? Mask_Portal : 0);
        if (destinationScene)
            destinationScene->mView->setSingleChildOn(isVisible(destinationCell, playerCell) ? 0 : 1);
        remove(id);
        mScene->addChild(surface);
        mEntries.emplace(id,
            Entry{ surface, destinationScene ? destinationScene->mView : nullptr,
                destinationScene ? destinationScene->mBodies : nullptr, cell, destinationCell, definition,
                [destinationScene](float dt, osg::FrameStamp* stamp, float nightEyeFactor) {
                    if (destinationScene)
                        destinationScene->update(dt, stamp, nightEyeFactor);
                } });
    }

    void Portals::bindSurface(PortalDefinition& definition, const MWWorld::Ptr& object, float yawOffset)
    {
        if (!object.isInCell() || !object.getRefData().isEnabled() || object.getCellRef().getCount() == 0)
            throw std::invalid_argument("Portal surface must be an enabled object in a cell");
        const auto& position = object.getRefData().getPosition();
        if (std::abs(position.rot[0]) > 1e-5f || std::abs(position.rot[1]) > 1e-5f)
            throw std::invalid_argument("Portal surface objects must be upright (yaw rotation only)");
        const auto model = object.getClass().getModel(object);
        if (model.empty())
            throw std::invalid_argument("Portal surface object must have a mesh");
        definition.mYaw = position.rot[2] + yawOffset;
        definition.mPosition = position.asVec3();
        const float scale = object.getCellRef().getScale();
        if (!std::isfinite(scale) || scale <= 0 || !std::isfinite(yawOffset))
            throw std::invalid_argument("Portal surface scale must be positive and its yaw finite");
        FaceVisitor visitor(
            osg::Matrix::scale(scale, scale, scale) * osg::Matrix::rotate(yawOffset, osg::Vec3f(0, 0, 1)));
        auto node = mResources->getSceneManager()->getInstance(
            Misc::ResourceHelpers::correctMeshPath(VFS::Path::Normalized(model)));
        node->accept(visitor);
        if (visitor.mVertices.empty())
            throw std::invalid_argument("Portal surface mesh has no triangles");
        float front = visitor.mVertices.front().y();
        float back = front;
        for (const auto& v : visitor.mVertices)
        {
            front = std::max(front, v.y());
            back = std::min(back, v.y());
        }
        // NIF meshes commonly have a shallow bevel or quantization error on an
        // otherwise flat face. Accept that thickness while still rejecting walls.
        const float faceTolerance = std::max(0.01f, (front - back) * 0.02f);
        definition.mTriangles.clear();
        definition.mSize.set(0, 0);
        for (std::size_t i = 0; i + 2 < visitor.mVertices.size(); i += 3)
        {
            const auto& a = visitor.mVertices[i];
            const auto& b = visitor.mVertices[i + 1];
            const auto& c = visitor.mVertices[i + 2];
            // The front face must be planar; side walls and rear faces are excluded.
            if (std::abs(a.y() - front) > faceTolerance || std::abs(b.y() - front) > faceTolerance
                || std::abs(c.y() - front) > faceTolerance)
                continue;
            const float area = (b.x() - a.x()) * (c.z() - a.z()) - (b.z() - a.z()) * (c.x() - a.x());
            if (std::abs(area) < 1e-6f)
                continue;
            // X/Z clockwise winding faces local +Y, irrespective of mesh winding.
            for (const auto& v : { a, area < 0 ? b : c, area < 0 ? c : b })
            {
                definition.mTriangles.emplace_back(v.x(), v.z());
                definition.mSize.x() = std::max(definition.mSize.x(), 2 * std::abs(v.x()));
                definition.mSize.y() = std::max(definition.mSize.y(), 2 * std::abs(v.z()));
            }
        }
        if (definition.mTriangles.empty())
        {
            // Some exporters triangulate a four-vertex face with tiny non-planar
            // offsets, or orient the face on a different local axis. Keep the
            // binding usable by deriving a rectangular aperture from its bounds.
            float minX = visitor.mVertices.front().x(), maxX = minX;
            float minZ = visitor.mVertices.front().z(), maxZ = minZ;
            for (const auto& v : visitor.mVertices)
            {
                minX = std::min(minX, v.x());
                maxX = std::max(maxX, v.x());
                minZ = std::min(minZ, v.z());
                maxZ = std::max(maxZ, v.z());
            }
            if (maxX - minX <= 1e-4f || maxZ - minZ <= 1e-4f)
                throw std::invalid_argument("Portal surface mesh has no usable face");
            definition.mTriangles = {
                { minX, minZ },
                { minX, maxZ },
                { maxX, maxZ },
                { minX, minZ },
                { maxX, maxZ },
                { maxX, minZ },
            };
            definition.mSize.set(maxX - minX, maxZ - minZ);
        }
        // Lift the portal slightly off the mesh to avoid depth fighting.
        definition.mPosition
            = osg::Vec3f(0, front + 0.1f, 0) * SceneUtil::portalFrame(definition.mPosition, definition.mYaw);
    }

    void Portals::remove(const std::string& id)
    {
        auto it = mEntries.find(id);
        if (it == mEntries.end())
            return;
        clearStraddlers();
        mScene->removeChild(it->second.mSurface);
        mEntries.erase(it);
    }

    void Portals::addCell(const MWWorld::CellStore* cell)
    {
        mActiveCells.insert(cell);
    }

    bool Portals::isVisible(const MWWorld::CellStore* cell, const MWWorld::CellStore* playerCell) const
    {
        return cell == playerCell
            || (playerCell && cell->isExterior() && playerCell->isExterior()
                && cell->getCell()->getWorldSpace() == playerCell->getCell()->getWorldSpace()
                && mActiveCells.contains(cell));
    }

    void Portals::removeCell(const MWWorld::CellStore* cell)
    {
        clearStraddlers();
        mActiveCells.erase(cell);
        // Definitions survive travel so a reverse entrance can be used on arrival.
        for (auto& [id, entry] : mEntries)
            if (entry.mCell == cell)
                entry.mSurface->setNodeMask(0);
    }

    void Portals::updateVisibility(
        const MWWorld::CellStore* playerCell, float duration, osg::FrameStamp* frameStamp, float nightEyeFactor)
    {
        updateStraddlers(playerCell);
        // Retained cells suspend mechanics; advance their existing animation
        // states once here, independently of how many portals view the cell.
        const auto world = MWBase::Environment::get().getWorld();
        for (const auto* cell : mActiveCells)
            if (!isVisible(cell, playerCell))
                cell->forEachConst([&](const MWWorld::ConstPtr& ptr) {
                    if (ptr.getClass().isActor() && ptr.getRefData().isEnabled() && ptr.getCellRef().getCount() > 0
                        && ptr.getRefData().getBaseNode())
                        if (auto* animation = const_cast<Animation*>(world->getRenderingManager()->getAnimation(ptr)))
                        {
                            // Mechanics normally hides distant actors in the player's
                            // coordinate space. A remote portal has a different eye.
                            auto* node
                                = const_cast<SceneUtil::PositionAttitudeTransform*>(ptr.getRefData().getBaseNode());
                            node->setNodeMask(Mask_Actor);
                            animation->setActive(SceneUtil::Skeleton::Active);
                            animation->runAnimation(duration);
                            osgUtil::UpdateVisitor visitor;
                            visitor.setFrameStamp(frameStamp);
                            visitor.setTraversalNumber(frameStamp->getFrameNumber());
                            node->accept(visitor);
                        }
                    return true;
                });
        for (auto& [id, entry] : mEntries)
        {
            entry.mSurface->setNodeMask(isVisible(entry.mCell, playerCell) ? Mask_Portal : 0);
            if (entry.mDestinationView)
            {
                const bool live = isVisible(entry.mDestinationCell, playerCell);
                entry.mDestinationView->setSingleChildOn(live ? 0 : 1);
                if (!live && isVisible(entry.mCell, playerCell))
                    entry.mUpdateDestination(duration, frameStamp, nightEyeFactor);
            }
        }
    }

    std::optional<Portals::Crossing> Portals::cross(
        const MWWorld::CellStore* cell, const osg::Vec3f& from, const osg::Vec3f& to, float height) const
    {
        const Entry* selected = nullptr;
        float earliest = 2;
        const osg::Vec3f offset(0, 0, height);
        for (const auto& [id, entry] : mEntries)
        {
            const auto& p = entry.mDefinition;
            if (!isVisible(entry.mCell, cell) || !p.mWalkThrough || p.mContinuous)
                continue;
            const auto hit = SceneUtil::portalCrossing(
                from + offset, to + offset, SceneUtil::portalFrame(p.mPosition, p.mYaw), p.mSize, p.mTriangles);
            if (hit && *hit < earliest)
            {
                earliest = *hit;
                selected = &entry;
            }
        }
        if (!selected)
            return std::nullopt;
        const auto& p = selected->mDefinition;
        const osg::Matrix exit = SceneUtil::portalFrame(p.mDestination, p.mDestinationYaw);
        const osg::Matrix warp = SceneUtil::portalViewTransform(exit, SceneUtil::portalFrame(p.mPosition, p.mYaw));
        return Crossing{ selected->mDestinationCell, to * warp,
            p.mDestinationYaw + static_cast<float>(osg::PI) - p.mYaw, warp };
    }

    std::vector<Portals::Destination> Portals::destinations() const
    {
        std::vector<Destination> result;
        for (const auto& [id, entry] : mEntries)
            if (entry.mDefinition.mWalkThrough && entry.mCell != entry.mDestinationCell)
                result.push_back({ entry.mCell, entry.mDestinationCell, entry.mDefinition.mDestination });
        return result;
    }

    bool Portals::hasContinuousPortals() const
    {
        return std::any_of(
            mEntries.begin(), mEntries.end(), [](const auto& item) { return item.second.mDefinition.mWalkThrough; });
    }

    const Portals::Entry* Portals::continuousExit(const Entry& entry) const
    {
        const auto& p = entry.mDefinition;
        for (const auto& [id, other] : mEntries)
        {
            const auto& q = other.mDefinition;
            if (&other != &entry && q.mWalkThrough && other.mCell == entry.mDestinationCell
                && other.mDestinationCell == entry.mCell && (q.mPosition - p.mDestination).length2() < 0.0001f
                && (q.mDestination - p.mPosition).length2() < 0.0001f && std::cos(q.mYaw - p.mDestinationYaw) > 0.99999f
                && std::cos(q.mDestinationYaw - p.mYaw) > 0.99999f)
                return &other;
        }
        return nullptr;
    }

    std::optional<Portals::ContinuousMovement> Portals::crossContinuous(const MWWorld::CellStore* cell,
        const osg::Vec3f& from, const osg::Vec3f& to, const osg::Vec3f& centerOffset, const osg::Vec3f& halfExtents,
        bool cylindrical, float boundsYaw) const
    {
        const Entry* selected = nullptr;
        const Entry* destination = nullptr;
        float earliest = 2;
        for (const auto& [id, entry] : mEntries)
        {
            const auto& p = entry.mDefinition;
            if (entry.mCell != cell || !p.mContinuous || !p.mWalkThrough)
                continue;
            const Entry* exit = continuousExit(entry);
            if (!exit)
                continue;
            const auto inverse = osg::Matrix::inverse(SceneUtil::portalFrame(p.mPosition, p.mYaw));
            const auto a = (from + centerOffset) * inverse;
            const auto b = (to + centerOffset) * inverse;
            const auto extent = SceneUtil::portalBodyHalfExtents(halfExtents, p.mYaw - boundsYaw, cylindrical);
            if (a.y() < -0.0001f || std::min(a.y(), b.y()) >= extent.y())
                continue;
            const float hit = a.y() <= extent.y() ? 0.f : (a.y() - extent.y()) / (a.y() - b.y());
            const auto leading = a + (b - a) * hit;
            if (std::abs(leading.x()) > p.mSize.x() * 0.5f + extent.x()
                || std::abs(leading.z()) > p.mSize.y() * 0.5f + extent.z())
                continue;
            if (hit < earliest)
            {
                earliest = hit;
                selected = &entry;
                destination = exit;
            }
        }
        if (!selected)
            return std::nullopt;
        const auto& p = selected->mDefinition;
        const auto entrance = SceneUtil::portalFrame(p.mPosition, p.mYaw);
        const auto exit = SceneUtil::portalFrame(p.mDestination, p.mDestinationYaw);
        const auto inverse = osg::Matrix::inverse(entrance);
        const osg::Vec3f a = (from + centerOffset) * inverse;
        const osg::Vec3f b = (to + centerOffset) * inverse;
        const osg::Vec3f extent = SceneUtil::portalBodyHalfExtents(halfExtents, p.mYaw - boundsYaw, cylindrical);
        if (!SceneUtil::portalSweepFits(a, b, extent, p.mSize)
            || !SceneUtil::portalSweepFits(a, b, extent, destination->mDefinition.mSize))
            return ContinuousMovement{ from, 0, osg::Matrix::identity(), false, true, {}, {} };
        const auto warp = SceneUtil::portalViewTransform(exit, entrance);
        auto vertices = SceneUtil::portalClippedSweep(a, b, extent);
        auto startVertices = SceneUtil::portalClippedSweep(a, a, extent);
        const auto localToExit = osg::Matrix::rotate(osg::PI, osg::Vec3f(0, 0, 1)) * exit;
        for (auto& vertex : vertices)
            vertex = vertex * localToExit;
        for (auto& vertex : startVertices)
            vertex = vertex * localToExit;
        const bool crossed = b.y() < 0;
        return ContinuousMovement{ crossed ? to * warp : to,
            crossed ? p.mDestinationYaw + static_cast<float>(osg::PI) - p.mYaw : 0,
            crossed ? warp : osg::Matrix::identity(), crossed, false, std::move(vertices), std::move(startVertices) };
    }

    std::optional<osg::Matrixd> Portals::cameraTransform(const MWWorld::CellStore* cell, const osg::Vec3f& owner,
        const osg::Vec3f& eye, MWWorld::CellStore** eyeCell, float* crossing) const
    {
        if (eyeCell)
            *eyeCell = const_cast<MWWorld::CellStore*>(cell);
        std::optional<osg::Matrixd> result;
        float earliest = 2;
        for (const auto& [id, entry] : mEntries)
        {
            const auto& p = entry.mDefinition;
            if (!isVisible(entry.mCell, cell) || !p.mWalkThrough)
                continue;
            const auto entrance = SceneUtil::portalFrame(p.mPosition, p.mYaw);
            const auto hit = SceneUtil::portalCrossing(owner, eye, entrance, p.mSize, p.mTriangles);
            if (hit && *hit < earliest)
            {
                earliest = *hit;
                if (crossing)
                    *crossing = *hit;
                if (eyeCell)
                    *eyeCell = entry.mDestinationCell;
                result = SceneUtil::portalViewTransform(
                    SceneUtil::portalFrame(p.mDestination, p.mDestinationYaw), entrance);
            }
        }
        return result;
    }

    double Portals::cameraHeightBlend(
        const MWWorld::CellStore* cell, const osg::Vec3f& owner, const osg::Vec3f& eye, double approachDistance) const
    {
        double blend = 1;
        for (const auto& [id, entry] : mEntries)
        {
            const auto& p = entry.mDefinition;
            if (entry.mCell != cell || !p.mWalkThrough || !continuousExit(entry))
                continue;
            const auto inverse = osg::Matrix::inverse(SceneUtil::portalFrame(p.mPosition, p.mYaw));
            const auto body = owner * inverse;
            const auto camera = eye * inverse;
            // Ignore openings beside the camera path or behind both body and eye.
            if (std::abs(body.x()) > p.mSize.x() * .5f || std::abs(camera.x()) > p.mSize.x() * .5f || body.y() < 0
                || (camera.y() > approachDistance && body.y() > approachDistance))
                continue;
            blend = std::min(blend, SceneUtil::portalCameraHeightBlend(camera.y(), approachDistance));
        }
        return blend;
    }

    void Portals::setCameraCell(const MWWorld::CellStore* cell)
    {
        for (auto& [id, entry] : mEntries)
        {
            entry.mSurface->setNodeMask(isVisible(entry.mCell, cell) ? Mask_Portal : 0);
            if (entry.mDestinationView)
                entry.mDestinationView->setSingleChildOn(isVisible(entry.mDestinationCell, cell) ? 0 : 1);
        }
        const auto rendering = MWBase::Environment::get().getWorld()->getRenderingManager();
        for (const auto* active : mActiveCells)
            rendering->setCellVisible(active, isVisible(active, cell));
    }

    void Portals::clearStraddlers()
    {
        for (auto& item : mStraddlers)
        {
            item->mCopyParent->removeChild(item->mCopy);
            osg::ref_ptr<osg::Group> parent;
            if (item->mParent.lock(parent))
            {
                // Object removal may already have detached the original node.
                if (item->mSource->containsNode(item->mObject))
                    parent->replaceChild(item->mSource, item->mObject);
                else
                    parent->removeChild(item->mSource);
            }
            item->mSource->removeChild(item->mObject);
        }
        mStraddlers.clear();
    }

    void Portals::updateStraddlers(const MWWorld::CellStore* cell)
    {
        clearStraddlers();
        if (!cell || !hasContinuousPortals())
            return;
        std::set<osg::Node*> visited;
        auto addObject = [&](const MWWorld::ConstPtr& ptr) {
            const auto world = MWBase::Environment::get().getWorld();
            if (ptr == world->getPlayerPtr()
                && world->getRenderingManager()->getCamera()->getMode() == Camera::Mode::FirstPerson)
                return true;
            auto* node = const_cast<SceneUtil::PositionAttitudeTransform*>(ptr.getRefData().getBaseNode());
            if (!node || !ptr.getRefData().isEnabled() || ptr.getCellRef().getCount() == 0 || node->getNumParents() != 1
                || !visited.insert(node).second)
                return true;
            for (const auto& [id, entry] : mEntries)
            {
                const auto& p = entry.mDefinition;
                const auto* destination = continuousExit(entry);
                if (entry.mCell != ptr.getCell() || !p.mWalkThrough || !destination)
                    continue;
                const auto entrance = SceneUtil::portalFrame(p.mPosition, p.mYaw);
                const auto inverse = osg::Matrix::inverse(entrance);
                const auto& sphere = node->getBound();
                const osg::Vec3f local = sphere.center() * inverse;
                if (std::abs(local.y()) > sphere.radius() || std::abs(local.x()) > p.mSize.x() * 0.5f + sphere.radius()
                    || std::abs(local.z()) > p.mSize.y() * 0.5f + sphere.radius())
                    continue;
                SceneUtil::CullSafeBoundsVisitor bounds;
                node->accept(bounds);
                if (!bounds.mBoundingBox.valid())
                    continue;
                const auto center = bounds.mBoundingBox.center() * inverse;
                const auto half = SceneUtil::portalHalfExtents(
                    (bounds.mBoundingBox._max - bounds.mBoundingBox._min) * 0.5f, p.mYaw);
                auto bodyCenter = center;
                if (ptr.getClass().isActor())
                {
                    const auto collisionHalf = MWBase::Environment::get().getWorld()->getHalfExtents(ptr);
                    bodyCenter
                        = (ptr.getRefData().getPosition().asVec3() + osg::Vec3f(0, 0, collisionHalf.z())) * inverse;
                }
                // Ownership follows the collision body, not the animated bounds:
                // leaning forward must not make both halves disappear early.
                // Visual overlap is independent of the physics aperture-fit test.
                // Shaped (surface-bound) openings test their own outline at both ends.
                const auto& exitDefinition = destination->mDefinition;
                if (!SceneUtil::portalBodyStraddles(bodyCenter.y(), center.y(), half.y())
                    || !SceneUtil::portalApertureContains(bodyCenter, p.mSize, p.mTriangles)
                    || !SceneUtil::portalApertureContains(
                        SceneUtil::portalExitLocal(bodyCenter), exitDefinition.mSize, exitDefinition.mTriangles))
                    continue;
                auto item = std::make_unique<Straddler>();
                item->mObject = node;
                item->mParent = node->getParent(0);
                item->mSource = new osg::Group;
                item->mSource->setName("Portal body source");
                item->mSource->setCullingActive(false);
                const auto plane = SceneUtil::portalExitPlane(entrance);
                // Plane 0 is used by the portal view and plane 1 by water's
                // transparent render bin. Keep object splitting independent.
                item->mSource->setCullCallback(new PortalBodyClip(plane));
                node->getParent(0)->replaceChild(node, item->mSource);
                item->mSource->addChild(node);

                const auto exit = SceneUtil::portalFrame(p.mDestination, p.mDestinationYaw);
                item->mCopy = new osg::MatrixTransform(SceneUtil::portalViewTransform(exit, entrance));
                item->mCopy->setName("Continuous portal object");
                item->mCopy->setNodeMask(node->getNodeMask());
                item->mCopy->setCullingActive(false);
                osg::ref_ptr<osg::Group> clipped = new osg::Group;
                clipped->setCullingActive(false);
                clipped->setCullCallback(new PortalBodyClip(osg::Plane(-plane.asVec4())));
                clipped->addChild(new SceneUtil::PortalObjectView(node));
                item->mCopy->addChild(clipped);
                item->mCopyParent = entry.mDestinationBodies && !isVisible(entry.mDestinationCell, cell)
                    ? entry.mDestinationBodies.get()
                    : mScene;
                item->mCopyParent->addChild(item->mCopy);
                mStraddlers.push_back(std::move(item));
                break;
            }
            return true;
        };
        for (const auto* activeCell : mActiveCells)
            if (isVisible(activeCell, cell))
                activeCell->forEachConst(addObject);
        addObject(MWBase::Environment::get().getWorld()->getPlayerPtr());
    }

    void Portals::clear()
    {
        clearStraddlers();
        for (const auto& [id, entry] : mEntries)
            mScene->removeChild(entry.mSurface);
        mEntries.clear();
        mActiveCells.clear();
    }
}
