plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.solvia.pedivem.pos"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.solvia.pedivem.pos"
        minSdk = 22
        targetSdk = 34
        versionCode = 1
        versionName = "1.0.0"
        // Endereço do painel. Troque aqui se o domínio mudar.
        buildConfigField("String", "PANEL_URL", "\"https://pedivem.solviaoficial.com/app/\"")
    }

    flavorDimensions += "maquininha"
    productFlavors {
        create("pagbank") {
            dimension = "maquininha"
            minSdk = 23
            buildConfigField("String", "VENDOR", "\"pagbank\"")
        }
        create("stone") {
            dimension = "maquininha"
            buildConfigField("String", "VENDOR", "\"stone\"")
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            // Assinatura de release: configure quando for publicar na loja da adquirente.
        }
    }
    buildFeatures { buildConfig = true }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
}

dependencies {
    implementation("androidx.appcompat:appcompat:1.6.1")
    implementation("androidx.webkit:webkit:1.11.0")
    "pagbankImplementation"("br.com.uol.pagseguro.plugpagservice.wrapper:wrapper:1.35.0")
}
