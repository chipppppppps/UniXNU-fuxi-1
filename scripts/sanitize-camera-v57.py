#!/usr/bin/env python3
"""Sanitize V57 (iPhone 17, 24A446) CMCapture.framework/V57 plists for fuxi Path B1.

Modeled on upstream iola1999/hackios-xnu-userland mkcameraresources.py and Redwood Path B1:
  - Disables Apple-ISP / ANE-only features consistently in the V57 plist files so both
    Camera.app (and 3rd-party AVFoundation clients) and cameracaptured agree on capabilities
    with zero split-brain BWGraph _resolveFormats: (-666) mismatches.
  - Clamps stillImageNoiseReductionAndFusionScheme > 1 -> 1 (Path B1 GNR passthrough +
    VCPHEVC software HEIC encoding) without modifying sealed SystemOS.
  - Staged into gpuaddon.bin under camera-v57/ and union-mounted over
    /System/Library/PrivateFrameworks/CMCapture.framework/V57 via bindfs before launchd.
"""
import argparse
import json
import plistlib
import shutil
import tempfile
from pathlib import Path

ISP_FEATURES = frozenset((
    "SmartStyleRenderingSupported",
    "SemanticRenderingSupported",
    "softISPSupported",
    "ConfigureForSoftISPSupport",
    "SWFRSupported",
    "DigitalFlashSupported",
    "DigitalFlashRawNightModeSupported",
    "ConfigureForDigitalFlashSupport",
    "DeepFusionSupported",
    "DeferredPhotoProcessingSupported",
    "LearnedFusionSupported",
    "LearnedNRSupported",
    "LearnedHRNRSupported",
    "StillImageGGMSupported",
    "SISSupported",
    "ConfigureForSISSupport",
    "SushiRawSupported",
    "HDRSupported",
    "10BitVideoHDRSupportedForProRes",
    "VideoSTFSupported",
    "VideoSTFMetadataEnabled",
    "VideoSTFMetadataSupported",
    "ConfigureForDepthDataDelivery",
    "ZeroShutterLagWithDepthSupported",
    "PortraitAutoSuggestSupported",
    "PortraitAutoSuggestEnabled",
    "BackgroundBlurSupported",
    "BackgroundReplacementSupported",
    "ReactionEffectsSupported",
    "StudioLightingSupported",
    "StudioAndContourPreviewRenderingSupported",
    "StagePreviewRenderingSupported",
    "ZeroShutterLagSupported",
    "UltraHighResolutionZeroShutterLagSupported",
    "ResponsiveShutterSupported",
    "IrisSupported",
    "IrisVideoStabilizationSupported",
    "LensSmudgeDetectionSupported",
    "SmartFramingSupported",
    "FaceAwareVideoStabilizationSupported",
    "CinematicFramingSupportedForContinuityCapture",
    "cinematicAudioCaptureSupported",
    "DynamicAspectRatioSupported",
    "geometricDistortionCorrection",
    "geometricDistortionCorrectionForSmartCropEnabled",
    "smartCameraSupported",
    "visionDataDeliverySupported",
    "realtimeFSDNetSupported",
    "objectDetectionSupported",
    "faceTrackingSupported",
    "livePhotoVitalityScoringSupported",
    "CaptureTimePhotoCurationSupported",
    "DeepZoomSupported",
    "GainMapSupported",
    "ContentAwareAWBSupported",
    "ContentAwareEnhancementSupported",
    "IntelligentDistortionCorrectionSupported",
    "MotionCompensatedTemporalFilteringSupported",
    "PocketDetectionSupported",
    "VideoGreenGhostMitigationSupported",
    "VideoGreenGhostOfflineMetadataEnabled",
    "previewQualityAdjustedPhotoFilterRenderingSupported",
    "lowlightSingleFrameHighlightRecoverySupported",
    "singleFrameHighlightRecoverySupported",
    "quadraQSubProcessingSupported",
    "ispMBNRSupported",
    "UsesPacked10BitFirmwareStillImageOutputPixelFormat",
    "CinematicVideoSupported",
    "CinematicVideoStabilizationSupported",
    "CinematicVideoStabilizationExtendedEnhancedSupported",
    "PreviewStabilizationSupported",
    "VideoStabilizationSupported",
    "VideoStabilizationAdaptiveOverscanSupported",
    "SpatialOverCaptureSupported",
    "ConfigureForSpatialOverCaptureSupport",
    "StereoPhotoCaptureSupported",
    "ConfigureForStereoPhotoCaptureSupport",
    "StereoVideoCaptureSupported",
    "MultiCamSupported",
    "SensorOutputLargerThanImageCircle",
    "SmartCropSupported",
))

OMITTED_KEYS = frozenset((
    "stillImageDepthDataType",
    "SupportedDepthDataFormats",
    "DepthDataFormats",
    "DepthCompanionFormat",
    "DepthDataDeliveryConfigurations",
    "MonocularStreamingDepth",
    "PortraitAutoSuggest",
    "PortraitSceneMonitoringParameters",
    "PortraitSceneMonitoringParametersByZoomFactor",
    "PersonSemantics",
    "SWFRVersion",
    "ColorConstancyVersion",
    "ColourConstancyParameters",
    "SmartStyleRenderingVersion",
    "SemanticRenderingVersion",
    "SemanticDevelopmentVersion",
    "SubjectRelightingPreviewVersion",
    "SupportedSemanticSegmentationMatteURNs",
))


def without_isp_features(value):
    if isinstance(value, dict):
        return {
            k: (False if k in ISP_FEATURES else without_isp_features(v))
            for k, v in value.items()
            if k not in OMITTED_KEYS
        }
    if isinstance(value, list):
        return [without_isp_features(v) for v in value]
    return value


def apply_path_b1(value, path="", hits=None):
    if hits is None:
        hits = []
    if isinstance(value, dict):
        for k, v in list(value.items()):
            if k == "stillImageNoiseReductionAndFusionScheme" and isinstance(v, int) and not isinstance(v, bool) and v > 1:
                hits.append((f"{path}.{k}", v, 1))
                value[k] = 1
            elif k == "CameraSensorOrientationCompensation" and isinstance(v, int) and not isinstance(v, bool) and v != 0:
                hits.append((f"{path}.{k}", v, 0))
                value[k] = 0
            elif k in ("SmartFramingZoomFactorsByFieldOfView", "BaseZoomFactorOverridesByAspectRatio") and isinstance(v, dict):
                for fk, fv in list(v.items()):
                    if isinstance(fv, (int, float)) and not isinstance(fv, bool) and abs(float(fv) - 1.0) > 1e-6:
                        hits.append((f"{path}.{k}.{fk}", fv, 1.0))
                        v[fk] = 1.0
            elif k == "MaxContinuousZoomFactorForDepthDataDelivery" and isinstance(v, (int, float)) and not isinstance(v, bool) and float(v) > 1.0 + 1e-6:
                hits.append((f"{path}.{k}", v, 1.0))
                value[k] = 1.0
            elif k == "FastSwitchingMainCaptureStreamFormat":
                hits.append((f"{path}.{k}", v, None))
                del value[k]
            elif k == "HighResStillImageDimensions" and isinstance(v, list):
                has_native_12mp = any(
                    isinstance(d, dict) and d.get("Width") == 4032 and d.get("Height") == 3024 and "Flavor" not in d
                    for d in v
                )
                if has_native_12mp:
                    filtered = [
                        d for d in v
                        if not (isinstance(d, dict) and (d.get("Width", 0) > 4032 or d.get("Flavor", 0) in (1, 2)))
                    ]
                    if filtered and len(filtered) < len(v):
                        hits.append((f"{path}.{k}", len(v), len(filtered)))
                        value[k] = filtered
                apply_path_b1(value[k], f"{path}.{k}", hits)
            elif (
                k == "Photo"
                and isinstance(v, dict)
                and v.get("SensorWidth") == 4224
                and v.get("SensorHeight") == 3024
                and "FESCompanionFormats" in v
            ):
                hits.append((f"{path}.{k}.FESCompanionFormats", len(v["FESCompanionFormats"]), 0))
                del v["FESCompanionFormats"]
                apply_path_b1(v, f"{path}.{k}", hits)
            else:
                apply_path_b1(v, f"{path}.{k}", hits)
    elif isinstance(value, list):
        for i, v in enumerate(value):
            apply_path_b1(v, f"{path}[{i}]", hits)
    return hits


def audit_sanitized(doc, filename, path_b1=True):
    def walk(o, cur=""):
        if isinstance(o, dict):
            for k, v in o.items():
                child = f"{cur}.{k}"
                if k in OMITTED_KEYS:
                    raise AssertionError(f"{filename}: forbidden key remained: {child}")
                if k in ISP_FEATURES and v not in (False, 0):
                    raise AssertionError(f"{filename}: ISP feature still enabled: {child}={v!r}")
                if path_b1 and k == "stillImageNoiseReductionAndFusionScheme" and isinstance(v, int) and not isinstance(v, bool) and v > 1:
                    raise AssertionError(f"{filename}: scheme not clamped: {child}={v!r}")
                walk(v, child)
        elif isinstance(o, list):
            for idx, item in enumerate(o):
                walk(item, f"{cur}[{idx}]")
    walk(doc)


def sanitize_dir(source: Path, output: Path, path_b1: bool = True):
    if not source.is_dir():
        raise SystemExit(f"Missing V57 source dir: {source}")
    if output.exists():
        shutil.rmtree(output)
    output.mkdir(parents=True, exist_ok=True)

    plist_count = 0
    modified_count = 0
    b1_hits = []
    total_bytes = 0

    for src in sorted(source.iterdir()):
        if not src.is_file() or src.suffix != ".plist":
            continue
        raw = src.read_bytes()
        orig = plistlib.loads(raw)
        cleaned = without_isp_features(orig)
        if path_b1:
            b1_hits.extend(apply_path_b1(cleaned, src.name))
        audit_sanitized(cleaned, src.name, path_b1=path_b1)
        if cleaned != orig:
            out_bytes = plistlib.dumps(cleaned, fmt=plistlib.FMT_BINARY)
            modified_count += 1
        else:
            out_bytes = raw
        # Re-parse serialized bytes to guarantee valid binary plist
        assert isinstance(plistlib.loads(out_bytes), (dict, list)), f"invalid plist {src.name}"
        dst = output / src.name
        dst.write_bytes(out_bytes)
        dst.chmod(0o644)
        plist_count += 1
        total_bytes += len(out_bytes)

    for required in ("CameraSetup.plist", "AVCaptureSession.plist"):
        if not (output / required).is_file():
            raise SystemExit(f"Missing required V57 plist after sanitize: {output / required}")

    return {
        "plist_count": plist_count,
        "modified_count": modified_count,
        "path_b1_overrides": len(b1_hits),
        "total_bytes": total_bytes,
    }


def self_test():
    with tempfile.TemporaryDirectory(prefix="fuxi-v57-test-") as td:
        src = Path(td) / "src"
        dst = Path(td) / "dst"
        src.mkdir()
        cam_setup = {
            "TuningParameters": {
                "PortTypeBack": {
                    "stillImageNoiseReductionAndFusionScheme": 5,
                    "SISSupported": True,
                    "HDRSupported": True,
                    "SmartStyleRenderingSupported": True,
                    "PersonSemantics": {"enabled": True},
                    "UsesPacked10BitFirmwareStillImageOutputPixelFormat": True,
                }
            }
        }
        av_sess = {
            "AVCaptureDevices": [{
                "uniqueName": "Back Camera",
                "Photo": {
                    "SensorWidth": 4224,
                    "SensorHeight": 3024,
                    "FESCompanionFormats": [{"Width": 2464, "Height": 1764}],
                    "FastSwitchingMainCaptureStreamFormat": "Photo",
                    "HighResStillImageDimensions": [
                        {"Width": 4032, "Height": 3024},
                        {"Width": 5712, "Height": 4284, "Flavor": 1},
                        {"Width": 8064, "Height": 6048, "Flavor": 2},
                    ],
                    "SmartFramingSupported": True,
                    "ZeroShutterLagSupported": True,
                    "IrisSupported": True,
                    "SupportedDepthDataFormats": ["hdis"],
                    "SupportedSemanticSegmentationMatteURNs": ["PersonSemanticsGlasses"],
                },
            }]
        }
        (src / "CameraSetup.plist").write_bytes(plistlib.dumps(cam_setup, fmt=plistlib.FMT_BINARY))
        (src / "AVCaptureSession.plist").write_bytes(plistlib.dumps(av_sess, fmt=plistlib.FMT_BINARY))
        report = sanitize_dir(src, dst, path_b1=True)
        assert report["plist_count"] == 2 and report["modified_count"] == 2
        cs = plistlib.loads((dst / "CameraSetup.plist").read_bytes())
        back = cs["TuningParameters"]["PortTypeBack"]
        assert back["stillImageNoiseReductionAndFusionScheme"] == 1
        assert back["SISSupported"] is False
        assert back["HDRSupported"] is False
        assert back["UsesPacked10BitFirmwareStillImageOutputPixelFormat"] is False
        assert "PersonSemantics" not in back
        av = plistlib.loads((dst / "AVCaptureSession.plist").read_bytes())
        photo = av["AVCaptureDevices"][0]["Photo"]
        assert "FESCompanionFormats" not in photo
        assert "FastSwitchingMainCaptureStreamFormat" not in photo
        assert len(photo["HighResStillImageDimensions"]) == 1
        assert photo["SmartFramingSupported"] is False
        assert "SupportedDepthDataFormats" not in photo
        print(f"PASS: sanitize-camera-v57 self-test ({json.dumps(report)})")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, help="Input CMCapture.framework/V57 directory")
    parser.add_argument("--output", type=Path, help="Output directory for sanitized V57 plists")
    parser.add_argument("--no-path-b1", action="store_true", help="Skip Path B1 overrides")
    parser.add_argument("--self-test", action="store_true", help="Run built-in unit self-test")
    args = parser.parse_args()

    if args.self_test:
        self_test()
        return
    if not args.source or not args.output:
        raise SystemExit("Require --source and --output (or --self-test)")
    report = sanitize_dir(args.source.expanduser().resolve(), args.output.expanduser().resolve(), path_b1=not args.no_path_b1)
    print(f"PASS: sanitized {report['plist_count']} V57 plists ({report['modified_count']} modified, {report['path_b1_overrides']} Path B1 overrides, {report['total_bytes']} bytes)")


if __name__ == "__main__":
    main()
