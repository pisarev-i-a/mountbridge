// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
@main struct ParserTests {
    static func main()throws {
        var passed=0
        func check(_ value:Bool,_ label:String) {precondition(value,label);passed+=1;print("PASS: "+label)}
        func rejects(_ label:String,_ body:()throws->Void) {do {try body();fatalError("accepted: "+label)} catch {passed+=1;print("PASS: "+label)}}
        func put(_ b:inout Data,_ p:Int,_ n:Int,_ v:UInt64) {for i in 0..<n {b[p+i]=UInt8(truncatingIfNeeded:v>>(i*8))}}
        var boot=Data(count:512)
        boot.replaceSubrange(3..<11,with:Data("NTFS    ".utf8));put(&boot,11,2,512);boot[13]=8
        put(&boot,40,8,131072);put(&boot,48,8,4);boot[64]=246;boot[68]=1;put(&boot,510,2,0xaa55)
        let g=try NTFSGeometry(boot,resourceSize:64*1024*1024)
        check(g.cluster==4096 && g.record==1024,"valid geometry")
        var huge=boot;put(&huge,40,8,UInt64.max)
        rejects("overflowed volume length rejected"){_=try NTFSGeometry(huge,resourceSize:UInt64.max)}
        var bad=boot;bad[13]=3
        rejects("non-power-of-two cluster rejected"){_=try NTFSGeometry(bad,resourceSize:UInt64.max)}
        rejects("truncated boot rejected"){_=try NTFSGeometry(boot.prefix(100),resourceSize:UInt64.max)}
        var mst=Data(count:1024);mst.replaceSubrange(0..<4,with:Data("FILE".utf8))
        put(&mst,4,2,48);put(&mst,6,2,3);put(&mst,48,2,0xaabb);put(&mst,50,2,0x1234);put(&mst,52,2,0x5678)
        put(&mst,510,2,0xaabb);put(&mst,1022,2,0xaabb)
        let fixed=try ntfsFixup(mst,magic:"FILE")
        check(try fixed.u16(510)==0x1234 && fixed.u16(1022)==0x5678,"512-byte transfer stride restored")
        var torn=mst;torn[1022]=0
        rejects("torn sector rejected"){_=try ntfsFixup(torn,magic:"FILE")}
        var overlap=mst;put(&overlap,4,2,508)
        rejects("update sequence array out of bounds rejected"){_=try ntfsFixup(overlap,magic:"FILE")}
        var run=Data(count:80);put(&run,0,4,0x80);put(&run,4,4,80);run[8]=1
        put(&run,24,8,3);put(&run,32,2,64);put(&run,40,8,16384);put(&run,48,8,16384);put(&run,56,8,12000)
        // Two physical runs, then a sparse cluster. Relative delta -2 is signed.
        run.replaceSubrange(64..<73,with:Data([0x11,2,10,0x11,1,0xfe,0x01,1,0]))
        let attr=try NTFSAttribute(NTFSBytes(data:run),geometry:g)
        check(attr.runs.count==3 && attr.runs[1].lcn==8 && attr.runs[2].lcn==nil,"signed run deltas and sparse run")
        var zero=run;zero[65]=0
        rejects("zero-length run rejected"){_=try NTFSAttribute(NTFSBytes(data:zero),geometry:g)}
        var negative=run;negative[66]=0xff
        rejects("negative physical run address rejected"){_=try NTFSAttribute(NTFSBytes(data:negative),geometry:g)}
        var high=run;put(&high,24,8,100)
        rejects("run coverage mismatch rejected"){_=try NTFSAttribute(NTFSBytes(data:high),geometry:g)}
        var compressed=run;put(&compressed,12,2,1)
        rejects("compressed stream fails explicitly"){try NTFSAttribute(NTFSBytes(data:compressed),geometry:g).requireReadable()}
        var encrypted=run;put(&encrypted,12,2,0x4000)
        rejects("encrypted stream fails explicitly"){try NTFSAttribute(NTFSBytes(data:encrypted),geometry:g).requireReadable()}
        var uninit=run;put(&uninit,56,8,20000)
        rejects("initialized size beyond EOF rejected"){_=try NTFSAttribute(NTFSBytes(data:uninit),geometry:g)}
        rejects("overflowing arithmetic rejected"){_=try ntfsAdd(UInt64.max,1)}
        rejects("overflowing offset multiplication rejected"){_=try ntfsMultiply(UInt64.max,4096)}
        rejects("negative byte range rejected"){_=try NTFSBytes(data:boot).slice(-1,2)}
        rejects("invalid UTF16 rejected"){_=try NTFSBytes(data:Data([0,0xd8])).string(0,1)}
        // Deterministic malformed-input corpus. Success is allowed for valid mutations;
        // trapping, unbounded reads, or memory-unsafe access is not.
        var rng:UInt64=0x4449534b50494c4f
        func random()->UInt64 {rng=rng &* 6364136223846793005 &+ 1;return rng}
        for _ in 0..<12000 {
            var data=[boot,mst,run][Int(random()%3)]
            for _ in 0..<Int(random()%12+1) {data[Int(random()%UInt64(data.count))]=UInt8(truncatingIfNeeded:random()>>32)}
            if random()%4==0 {data=Data(data.prefix(Int(random()%UInt64(data.count))))}
            _=try? NTFSGeometry(data,resourceSize:64*1024*1024)
            _=try? ntfsFixup(data,magic:"FILE")
            _=try? NTFSAttribute(NTFSBytes(data:data),geometry:g)
            if let f=try? ntfsFixup(data,magic:"FILE") {_=try? NTFSRecord(f,id:0,geometry:g)}
        }
        check(true,"12000 malformed parser cases completed without traps")
        print("\(passed) native parser checks passed")
    }
}
