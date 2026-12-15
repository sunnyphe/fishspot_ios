import SwiftUI

/// 「用哪个地图导航？」选择按钮。
///
/// confirmationDialog 必须挂在触发它的按钮本身上：挂在页面根视图时，
/// 弹出式呈现（iPad / 横屏等）会以整页中心为锚点，浮层跑到屏幕中间
/// 而不是按钮旁边。挂到按钮上后，系统会把锚点对准该按钮。
struct MapAppChoiceButton<Label: View>: View {
    let lat: Double
    let lng: Double
    let name: String
    let label: () -> Label

    @State private var showChoice = false

    init(lat: Double, lng: Double, name: String, @ViewBuilder label: @escaping () -> Label) {
        self.lat = lat
        self.lng = lng
        self.name = name
        self.label = label
    }

    var body: some View {
        Button {
            showChoice = true
        } label: {
            label()
        }
        .buttonStyle(.plain)
        .confirmationDialog("用哪个地图导航？", isPresented: $showChoice, titleVisibility: .visible) {
            ForEach(MapApp.allCases) { app in
                Button(app.title) {
                    MapLauncher.navigate(app, lat: lat, lng: lng, name: name)
                }
            }
            Button("取消", role: .cancel) {}
        }
    }
}
