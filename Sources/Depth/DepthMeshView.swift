import SwiftUI
import SceneKit

/// Orbit/pinch preview of the frame displaced by its depth.
struct DepthMeshView: UIViewRepresentable {
    let image: CGImage
    let depth: DepthMap
    let relief: Double

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .black
        view.allowsCameraControl = true
        let scene = SCNScene()
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.position = SCNVector3(0, 0, 2.4)
        scene.rootNode.addChildNode(camera)
        let mesh = SCNNode()
        mesh.name = "mesh"
        scene.rootNode.addChildNode(mesh)
        view.scene = scene
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        view.scene?.rootNode.childNode(withName: "mesh", recursively: false)?.geometry = geometry()
    }

    private func geometry() -> SCNGeometry {
        let aspect = Double(image.height) / Double(image.width)
        let columns = 200
        let rows = max(2, Int(Double(columns) * aspect))
        var points: [SCNVector3] = []
        var coordinates: [CGPoint] = []
        var depths: [Float] = []
        for row in 0..<rows {
            let v = Double(row) / Double(rows - 1)
            for column in 0..<columns {
                let u = Double(column) / Double(columns - 1)
                let x = Int(u * Double(depth.width - 1)), y = Int(v * Double(depth.height - 1))
                let d = Float(depth.values[y * depth.width + x])
                depths.append(d)
                let z: Double = (Double(d) - 0.5) * 0.8 * relief
                points.append(SCNVector3(Float((u - 0.5) * 2), Float((0.5 - v) * 2 * aspect), Float(z)))
                coordinates.append(CGPoint(x: u, y: v))
            }
        }
        var indices: [Int32] = []
        func triangle(_ a: Int, _ b: Int, _ c: Int) {
            let low = min(depths[a], min(depths[b], depths[c]))
            let high = max(depths[a], max(depths[b], depths[c]))
            if high - low < 0.12 {   // cut at silhouettes instead of stretching across them
                indices.append(Int32(a)); indices.append(Int32(b)); indices.append(Int32(c))
            }
        }
        for row in 0..<(rows - 1) {
            for column in 0..<(columns - 1) {
                let i = row * columns + column
                triangle(i, i + columns, i + 1)
                triangle(i + 1, i + columns, i + columns + 1)
            }
        }
        let result = SCNGeometry(
            sources: [SCNGeometrySource(vertices: points), SCNGeometrySource(textureCoordinates: coordinates)],
            elements: [SCNGeometryElement(indices: indices, primitiveType: .triangles)])
        let material = SCNMaterial()
        material.diffuse.contents = image
        material.lightingModel = .constant
        material.isDoubleSided = true
        result.materials = [material]
        return result
    }
}
