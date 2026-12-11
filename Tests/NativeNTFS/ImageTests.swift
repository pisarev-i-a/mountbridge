// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
@main struct ImageTests {
    static func main()throws {
        let image=try NTFSImage(path:CommandLine.arguments[1]),reader=try image.reader(),g=reader.geometry
        var passed=0
        func check(_ value:Bool,_ label:String){precondition(value,label);passed+=1;print("PASS: "+label)}
        func rejects(_ label:String,_ body:()throws->Void){do{try body();fatalError("accepted: "+label)}catch{passed+=1;print("PASS: "+label)}}
        func put(_ b:inout Data,_ p:Int,_ n:Int,_ v:UInt64){for i in 0..<n{b[p+i]=UInt8(truncatingIfNeeded:v>>(i*8))}}
        let ref=try reader.resolve("/small.txt")
        rejects("stale MFT sequence reference rejected"){_=try reader.info(ref ^ (UInt64(1)<<63))}
        check(try reader.readFile(ref,offset:UInt64.max,length:100).isEmpty,"read beyond EOF returns empty")
        rejects("oversized single read rejected"){_=try reader.readFile(ref,offset:0,length:5*1024*1024)}
        let k=UInt64(g.cluster)
        var bytes=Data(count:80);put(&bytes,0,4,0x80);put(&bytes,4,4,80);bytes[8]=1
        put(&bytes,24,8,2);put(&bytes,32,2,64);put(&bytes,40,8,3*k);put(&bytes,48,8,3*k);put(&bytes,56,8,3*k-15)
        // Logical cluster 0: physical 10. Cluster 1: sparse. Cluster 2: physical 8.
        bytes.replaceSubrange(64..<73,with:Data([0x11,1,10,0x01,1,0x11,1,0xfe,0]))
        let attr=try NTFSAttribute(NTFSBytes(data:bytes),geometry:g)
        var expected=try image.read(10*k,Int(k));expected.append(Data(count:Int(k)));expected.append(try image.read(8*k,Int(k)-15));expected.append(Data(count:15))
        check(try reader.stream(attr,offset:0,length:Int(3*k))==expected,"physical/sparse/uninitialized extents produce exact bytes")
        check(try reader.stream(attr,offset:k-7,length:Int(k)+21)==expected.subdata(in:Int(k)-7..<Int(2*k)+14),"unaligned read crosses fragmented and sparse extents")
        rejects("short boot I/O rejected"){_=try NTFSReader(size:image.size,read:{_,_ in Data(count:511)})}
        rejects("short metadata I/O rejected"){
            _=try NTFSReader(size:image.size,read:{offset,length in try image.read(offset,offset==0 ? length : max(0,length-1))})
        }
        var revoked=false
        let unplug=try NTFSReader(size:image.size,read:{offset,length in if revoked{throw NTFSReadError.io};return try image.read(offset,length)})
        revoked=true
        rejects("resource loss during file read propagates as failure"){_=try unplug.readFile(ref,offset:0,length:32)}
        rejects("resource loss during directory read propagates as failure"){_=try unplug.entries(5)}
        check(reader.folded("Caf\u{00e9}.txt") != reader.folded("Cafe\u{0301}.txt"),"NTFS lookup does not normalize distinct UTF16 names")
        let bridge=try MBOwnNTFS(size:image.size,reader:{try? image.read($0,$1)})
        check(bridge.label==reader.label && bridge.serial==g.serial,"native bridge uses the original engine")
        let lookup=try bridge.lookup(5,name:"SMALL.TXT")
        check(lookup["name"] as? String == "small.txt","native bridge returns canonical stored spelling")
        let data=try bridge.read(ref,offset:0,length:1024)
        check(try data==reader.readFile(ref,offset:0,length:1024),"native bridge returns original file bytes")
        print("\(passed) native image/bridge checks passed")
    }
}
