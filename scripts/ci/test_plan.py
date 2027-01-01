#!/usr/bin/env python3
"""Build complete, disjoint test selections from discovered identifiers."""
import argparse
from collections import Counter, defaultdict
from typing import NamedTuple
import re
import xml.etree.ElementTree as ET


# Keep the hosted WKWebView browser target and integration process boundaries
# isolated so browser/WebKit stalls never starve unit tests or simulator teardown.
IOS_BROWSER_TARGET = "GrafttyMobileBrowserTests"

IOS_INTEGRATION_GROUPS = (
    ("GrafttyMobileKitTests/RemoteConnectionCoordinatorTests",),
    ("GrafttyRemoteClientTests/SSHAuthLoopbackTests",
     "GrafttyRemoteClientTests/SSHTerminalLoopbackTests"),
    ("GrafttyMobileKitTests/RemoteConnectionReconnectTests",
     "GrafttyRemoteClientTests/SSHPanesAndControlLoopbackTests"),
)
IOS_INTEGRATION_SUITES = tuple(suite for group in IOS_INTEGRATION_GROUPS for suite in group)

# Run these alone, after all ordinary helpers exit. Process-local AppKit
# objects and listeners bound to port 0 normally need no host-wide lock.
MAC_ISOLATED_SUITES = {
    # Application activation, key windows, focus and system pasteboard.
    "AgentNotificationActivationTests", "DeleteWorktreeConfirmationTests",
    "FilePreviewCollectionTests", "FilePreviewWindowTests", "GhosttyClipboardReadTests",
    # Launches a SwiftUI app in a child process and repeatedly shows and hides preview windows.
    "FilePreviewWindowConstraintTests",
    # Renders in child processes and fails if a frame or key echo is 40 to 100 ms late.
    "MacPagedOutputDeadlockTests",
    "PairingVisibilityObserverWindowTests", "TerminalFocusBindingSyncTests",
    # Real browser processes.
    "CodexBrowserLauncherTests", "DedicatedChromeBackendTests",
    "DedicatedChromeNavigationTests", "DedicatedChromeViewportTests",
    # Native daemons, PTYs and attach sockets.
    "PagedZmxAttachEngineTests", "ZmxAttachEngineTests", "ZmxClientRestoreIntegrationTests",
    "ZmxNativeHostManagedIntegrationTests", "ZmxResizePropagationTests",
    "ZmxSurvivalIntegrationTests", "WebServerIntegrationTests",
    # Port reuse, listener collisions and host socket inspection.
    "DarwinLibprocSocketScannerTests", "PortScanObserverTrackerTests",
    "WebServerAsyncLifecycleTests", "WebServerPortInUseTests", "WebServerTerminationTests",
    "RunnerTailcatLinkTests", "TailcatHostIntegrationTests", "TailcatIntegrationTests",
}


# Slow non-isolated suites that would otherwise turn a 20-suite batch into a
# 70-100s tail bottleneck. Schedule each as its own batch at the front of the
# parallel worker queue so it overlaps with the fast batches.
MAC_HEAVY_SUITES = {
    "LinuxHostPackagingTests",
    "RendererBuildTests",
}


class MacBatch(NamedTuple):
    pattern: str
    modules: tuple[str, ...]
    isolated: bool


def mac_filters(test_ids, batch_size=20):
    return [batch.pattern for batch in mac_batches(test_ids, batch_size)]


def mac_batches(test_ids, batch_size=20):
    suites = defaultdict(set)
    for identifier in test_ids:
        module, separator, name = identifier.partition(".")
        if not separator or not re.fullmatch(r"\w+", module) or not name:
            raise ValueError(f"Invalid discovered test identifier: {identifier!r}")
        if module != "OwnershipModelTests":
            suites[name.split("/", 1)[0]].add(module)
    if not suites:
        raise ValueError("No non-ownership tests were discovered")

    # Pack by bundle to avoid starting many helpers for a single filter.
    # Keep shared suite names together even on legacy aggregate builds.
    groups = defaultdict(list)
    heavy = []
    isolated = []
    for name in sorted(suites):
        modules = tuple(sorted(suites[name]))
        if name in MAC_ISOLATED_SUITES:
            isolated.append((modules, [name]))
        elif name in MAC_HEAVY_SUITES:
            heavy.append((modules, [name]))
        else:
            groups[modules].append(name)
    regular = [(modules, names[i:i + batch_size]) for modules, names in groups.items()
               for i in range(0, len(names), batch_size)]
    batches = []
    for modules, names in heavy + regular + isolated:
        # Swift Testing can match names with the module removed.
        pattern = ("^(?:(?:" + "|".join(map(re.escape, modules)) + r")\.)?(" +
                   "|".join(map(re.escape, names)) + r")(/|$)")
        batches.append(MacBatch(pattern, modules, names[0] in MAC_ISOLATED_SUITES))
    compiled = [re.compile(batch.pattern) for batch in batches]
    for identifier in test_ids:
        expected = 0 if identifier.startswith("OwnershipModelTests.") else 1
        for spelling in (identifier, identifier.split(".", 1)[1]):
            if sum(bool(pattern.search(spelling)) for pattern in compiled) != expected:
                raise ValueError(f"Ambiguous test selection: {identifier}")
    return batches


def verify_swift_results(test_ids, result_paths, *, include_ownership=False):
    """Require one result (including disabled tests) for every discovered ID."""
    actual = Counter()
    for path in result_paths:
        try:
            result = ET.parse(path)
        except (ET.ParseError, OSError) as error:
            raise ValueError(f"Incomplete Swift test results in {path}; inspect the matching batch transcript") from error
        for test in result.iter("testcase"):
            module, separator, suite = test.attrib["classname"].partition(".")
            # Swift Testing lists nested suites with '/', but xUnit uses '.'.
            prefix = module + "." + suite.replace(".", "/") + "/" if separator else module + "."
            actual[prefix + test.attrib["name"]] += 1
    return verify_inventory(test_ids, actual, include_ownership=include_ownership)


def verify_xctest_results(test_ids, transcript_paths):
    """Serial XCTest emits completion records but no SwiftPM xUnit report."""
    completion = re.compile(r"^Test Case '-\[(\S+) (\S+)\]' (passed|skipped|failed) \(")
    actual = Counter()
    for path in transcript_paths:
        for line in path.read_text().splitlines():
            match = completion.match(line)
            if match:
                classname, name, status = match.groups()
                if status == "failed":
                    raise ValueError(f"Failed XCTest {classname}/{name} in {path}")
                actual[classname + "/" + name] += 1
    return verify_inventory(test_ids, actual)


def verify_inventory(test_ids, actual, *, include_ownership=False):
    expected = Counter(identifier for identifier in test_ids
                       if include_ownership or not identifier.startswith("OwnershipModelTests."))
    missing, unexpected = expected - actual, actual - expected
    if missing or unexpected:
        raise ValueError(f"Test inventory mismatch: missing={dict(missing)}, unexpected={dict(unexpected)}")
    return sorted(actual)


def ios_selects(group, identifier):
    browser = identifier == IOS_BROWSER_TARGET or identifier.startswith(IOS_BROWSER_TARGET + "/")
    integration = any(identifier == suite or identifier.startswith(suite + "/")
                      for suite in IOS_INTEGRATION_SUITES)
    if group == "browser":
        return browser
    if group == "integration":
        return integration
    if group == "unit":
        return not browser and not integration
    raise ValueError(f"Unknown iOS test group: {group}")


def ios_arguments(group):
    ios_selects(group, "")  # Validate before constructing xcodebuild arguments.
    if group == "browser":
        return ["-only-testing:" + IOS_BROWSER_TARGET]
    if group == "integration":
        return ["-only-testing:" + suite for suite in IOS_INTEGRATION_SUITES]
    return ["-skip-testing:" + IOS_BROWSER_TARGET] + ["-skip-testing:" + suite for suite in IOS_INTEGRATION_SUITES]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("group", choices=("unit", "browser", "integration", "all"))
    args = parser.parse_args()
    if args.group in ("unit", "all"):
        print(" ".join(ios_arguments("unit")))
    if args.group in ("browser", "all"):
        print(" ".join(ios_arguments("browser")))
    if args.group in ("integration", "all"):
        for group in IOS_INTEGRATION_GROUPS:
            print(" ".join("-only-testing:" + suite for suite in group))
