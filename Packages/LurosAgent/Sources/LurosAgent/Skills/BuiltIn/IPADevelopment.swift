extension BuiltInSkills {
    static let ipaDevelopment = SkillDocument(
        name: "apelintest-ipa-development",
        description: "A project whose build hands back an .ipa instead of a deb: creating it from an app template with output_format ipa, what the description and entitlements carry, the build, sharing it from Distribute… for another certificate, installing it on this device and removing it again, and testing the app it made.",
        body: """
        # IPA projects

        An `ipa` project builds one app and hands back `Payload/<Name>.app/` zipped:
        the bytes the `sign` step left, signed again for a certificate when someone
        installs it elsewhere. It installs nothing as a package, and a package
        manager never sees it. Everything else about the project — products,
        configurations, steps — is an app project's (luros-project-description).

        ## Creating one
        - `luros_project_create` with an app template (`com.xyzl.idetest.dev.app/…`)
          and `output_format: "ipa"`. Never the empty workspace, and never a deb
          project whose `format` is edited afterwards: the create path writes the
          whole description in one go, and its packaging baseline is that
          description.
        - The New Project screen offers the same choice under **Output** while an
          app template is ticked, so the agent and the screen make the same
          project.
        - `output_format` is an app template's alone. A workspace builds what its
          script writes (apelintest-external-build); a tweak, a command line tool and
          a preference bundle are deb projects.

        ## What the create path writes
        - `package.format: "ipa"` with `kind: "app"` and exactly one app
          product — the two things the check's ipa rule enforces — `layout: []`,
          and none of `depends`, `dependsByBootstrap`, `recommends`,
          `suggests`, `conflicts`, `breaks`, `replaces`, `provides`,
          `maintainerScripts` or `tweakFilter`: the schema refuses each of them
          on an ipa project, so one that carries any does not open.
        - More products are allowed only as extensions: an appex product
          (up to eight) is the app's extension, and the packager puts each at
          `Payload/<app>.app/PlugIns/<name>.appex`. A widget is one —
          `type: "appex"`, `infoPlist` with
          `NSExtension.NSExtensionPointIdentifier` =
          `com.apple.widgetkit-extension` and a `CFBundleIdentifier` under the
          app's — with its own `compile`, `link`, `bundle-resources`, `lipo`,
          `sign` steps; the build links it for `_NSExtensionMain` itself. The
          project's entitlements are the app's; an extension that needs one of
          its own takes `entitlements` on its product.
        - `arm64` for both bootstraps: an app that runs on ordinary iOS, not
          `arm64e`.
        - The entitlements are a container app's: `get-task-allow` and nothing
          else. **No `platform-application`, no `no-sandbox`** — those belong to an
          app installed into a bootstrap for the jailbreak, and the same `.ipa`
          must install on a device without one. Should the user actually want the
          jailbroken app, say what that costs and keep the project a deb app
          instead, where those entitlements are the template's.
        - The code is ordinary UIKit and Foundation. Private frameworks, a
          bootstrap's headers and anything reading another app's container are
          refused by the App Store and by a signed install elsewhere: leave them
          out of an ipa project.

        ## Build
        - `luros_project_build` compiles, links, makes the dSYM, signs with the
          project's entitlements and only then writes the `.ipa`, so the file it
          records with `format: "ipa"` carries the bytes that were signed.
        - The artifact is a `package` artifact like a deb's, with an `id` and a
          `digest`. It is never a deb: do not rename it, do not wrap it into a
          package of your own, and do not copy it into the project.
        - A release build of an ipa project goes to the user only through
          Distribute… ▸ Share `.ipa`. `luros_package_publish` takes debs;
          never publish an ipa to a package repository, and never write one into
          `debs/`.

        ## Installing it on this device
        - `luros_package_install` takes the ipa artifact's `id` and `digest`. The
          host checks the digest against the record, unpacks the `.ipa` in private
          staging, refuses a `com.apple.` bundle id, signs every Mach-O with `ldid`
          where staging holds it, reads the signed copy back, ends whatever still
          runs from the app it replaces, and puts the bundle at
          `<install root>/Applications` — copied beside it first when staging is
          on another volume, so only renames change what the device holds; the
          bundle that was there is renamed aside first and put back if anything
          after it fails. It then registers
          through Luros's bundled icli registrar, reads `icli app list` back as the receipt, and appears
          in `luros_package_list` with an `installationID`.
        - `luros_package_remove` takes it off through the same registrar, then the bundle goes.
        - Never install, uninstall or register it another way: not `icli app
          install`, not `icli pkg install`, not `dpkg`, not `apt`, and no
          `uicache` of your own.
        - A bundle id is permanent once the app is installed (the
          apelintest-packaging-and-install skill's Package identity): a new one is
          another app beside it, and the old one stays until it is removed. Settle
          it with the user before the first install. Installing the same bundle id
          again replaces the app in place — from this project or another — so a
          rebuild goes in without a removal first, and its container and
          preferences stay. An app a dpkg package lists, or another bundle id
          already at that path, is refused; the message says which.
        - Installing needs no package dependency and no maintainer script: an
          app's data folders are made by the system on first launch, in its own
          container.

        ## Testing the app it made
        - Launch it with `icli` or the screen tools and read what it draws; a blank
          template page is enough to prove it installed and runs. A log line the
          app writes with `os_log` comes back from `luros_log_read` with the
          app's process name.
        - A crash is read before anything is changed (apelintest-crash-triage). Keep
          the build's dSYM.
        - The whole loop — build, install, launch, remove — is run with
          `luros_project_build`, `luros_package_install`,
          `luros_package_remove`: nothing about it needs the terminal.
        """,
    )
}
