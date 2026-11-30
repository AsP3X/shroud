pluginManagement {
    repositories {
        google {
            content {
                includeGroupByRegex("com\\.android.*")
                includeGroupByRegex("com\\.google.*")
                includeGroupByRegex("androidx.*")
            }
        }
        mavenCentral()
        gradlePluginPortal()
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        // sherpa-onnx, repacked and committed (vendor/sherpa-onnx/VENDORED.md): upstream ships its
        // AAR only on GitHub releases. Listed first and limited to its own group, so it serves
        // nothing else and that group is found here before any remote repository is asked.
        maven {
            url = uri("vendor/sherpa-onnx")
            content { includeGroup("com.k2fsa.sherpa") }
        }
        google()
        mavenCentral()
    }
}

rootProject.name = "shroud"
include(":app")
