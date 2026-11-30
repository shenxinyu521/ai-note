import NoteCore
import SwiftUI

@main
struct NotesApp: App {
    @State private var dependencies: AppDependencies?

    var body: some Scene {
        WindowGroup {
            Group {
                if let dependencies {
                    RootView()
                        .environment(\.dependencies, dependencies)
                } else {
                    ProgressView()
                }
            }
            .frame(minWidth: 900, minHeight: 600)
            .task {
                if dependencies == nil {
                    dependencies = await AppDependencies.make()
                }
            }
        }
    }
}
