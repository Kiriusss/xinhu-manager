import Foundation
@main struct CheckOPD {
    static func main() {
        var b = [UInt8](repeating:0,count:296)
        precondition(OPDSample(b) == nil && OPDSample([]) == nil)
        b[0]=1; b[4]=40; b[5]=1; b[16]=15; b[35]=49
        b[50]=188; b[51]=2; b[106]=88; b[107]=2
        b[152]=1; b[155]=71; b[171]=120; b[208]=1; b[209]=54
        b[220]=24; b[221]=252; b[222]=255; b[223]=255
        let s = OPDSample(b)!
        precondition(s.cpu.max()==70 && s.gpu.max()==60 && s.amps == -1 && s.percent==54)
        precondition(s.gpuBusy==71 && s.refresh==120)
        b[16]=0
        precondition(OPDSample(b)!.cpu.isEmpty && OPDSample(b)!.percent==nil)
        b[0]=2
        precondition(OPDSample(b)==nil)
    }
}
