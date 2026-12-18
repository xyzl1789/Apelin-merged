import Foundation

/// The skills every session has, one file each in `BuiltIn/`. They are
/// source, not bundle resources: a resource bundle's accessor would carry the
/// build machine's path into the binary.
///
/// What they say about the device was read from Apelin's own templates and
/// pipeline and from the sibling apps' sources and notes (Irisin's installer,
/// icli, Xrash, iGhostVT, Fila, LookInside's tweak) and roothide's developer
/// notes; a claim nobody has seen hold on a device stays out.
enum BuiltInSkills {
    static let all: [SkillDocument] = [
        tweakDevelopment,
        bootstrapPaths,
        tweakRuntime,
        preferenceBundle,
        projectDescription,
        externalBuild,
        deviceExecutables,
        packagingAndInstall,
        ipaDevelopment,
        packageDependencies,
        crashTriage,
        deviceCLI,
        fridaDebugging,
        nativeReverseAnalysis,
        iosRuntimeDebugging,
        gitWorkflow,
        createPlugin,
        githubActions,
        packageRepository,
        packageDepiction,
        grillMe,
        androidDevelopment,
    ]

    /// 内置技能通常以 `apelin-` 开头；`grill-me` 保留用户输入时的名称。
    /// 同名用户技能仍由 SkillCatalog 明确报告冲突，不能覆盖内置技能。
    /// 旧记录中的不带前缀名称，在没有同名技能时由 legacyNames 解析。
    static let legacyNames: [String: String] = [
        "luros-create-plugin": "apelin-create-plugin",
        "tweak-development": "apelin-tweak-development",
        "bootstrap-paths": "apelin-bootstrap-paths",
        "tweak-runtime": "apelin-tweak-runtime",
        "preference-bundle": "apelin-preference-bundle",
        "project-description": "apelin-project-description",
        "external-build": "apelin-external-build",
        "packaging-and-install": "apelin-packaging-and-install",
        "package-dependencies": "apelin-package-dependencies",
        "crash-triage": "apelin-crash-triage",
    ]
}
