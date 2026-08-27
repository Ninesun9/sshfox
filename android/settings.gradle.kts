// SSHFox Android
//
// 分成两个模块,这个划分是刻意的:
//
//   core  —— 纯 Kotlin/JVM,**不依赖 Android SDK**。远端命令层、路径沙盒、
//            权限判定、SSE 解码、Skill 解析、任务同步格式全在这里。
//   app   —— Android + Compose 界面,以及 SSH / Keystore / 生物识别等平台实现。
//
// 好处有三:
// 1. 这些逻辑本来就与平台无关,放进纯 JVM 模块能从结构上强制它保持无关——
//    想在里面 import android.* 会直接编译不过。
// 2. 没有 Android SDK 也能编译和跑 core 的全部测试(CI 上也便宜)。
// 3. 它与 iOS 端是逐条对应的移植,两边行为漂移时测试会先叫。

rootProject.name = "sshfox-android"

include(":core")
include(":app")

pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}
