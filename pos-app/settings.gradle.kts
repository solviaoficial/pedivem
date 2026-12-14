pluginManagement {
    repositories { google(); mavenCentral(); gradlePluginPortal() }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
        // SDK oficial do PagBank (PlugPagServiceWrapper)
        maven { url = uri("https://github.com/pagseguro/PlugPagServiceWrapper/raw/master") }
    }
}
rootProject.name = "PedivemPOS"
include(":app")
