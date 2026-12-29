import simd

@main enum HandoffTests {
    static func main() {
        let flip = simd_quatf(angle:.pi,axis:[1,0,0])
        let rear = simd_quatf(angle:0.9,axis:[0,1,0])
        var pose = simd_float4x4(rear)
        pose[3] = [3,1,2,1]
        let reference = MotionReference(pose:pose,attitude:rear)
        let front = reference.seed(rear * flip)
        precondition(simd_distance(front[2],-pose[2]) < 0.001 && front[3] == pose[3])
        var check = RegistrationCheck()
        func test(_ local:simd_float4x4,_ t:Double,_ epoch:Int=0) -> Bool {
            check.verify(world:front,local:local,epoch:epoch,time:t,closeUp:true)
        }
        let eye = matrix_identity_float4x4
        precondition(!test(eye,0) && !test(eye,0.01))
        precondition(test(eye,0.5))
        precondition(!test(eye,1,1) && !test(eye,5,1))
        var shifted = eye
        shifted[3].x = 0.05
        precondition(!test(shifted,5.5,1))
        precondition(!test(simd_float4x4(flip),6,1))
        shifted[3].x = .nan
        precondition(!test(shifted,6.5,1))
        print("PASS front/rear rotation, time, tracking epochs and registration consistency")
    }
}
