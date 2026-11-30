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
        // AAR only on GitHub releases. Exclusive: this repository serves nothing but its own
        // group, and google() and mavenCentral() are never asked for that group.
        exclusiveContent {
            forRepository {
                maven { url = uri("vendor/sherpa-onnx") }
            }
            filter { includeGroup("com.k2fsa.sherpa") }
        }
        google()
        mavenCentral()
    }
}

rootProject.name = "shroud"
include(":app")
