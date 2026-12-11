// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

@objc(MBOwnNTFS) public final class MBOwnNTFS:NSObject {
    private let engine:NTFSReader
    @objc public init(size:UInt64,reader:@escaping (UInt64,Int)->Data?)throws {
        engine=try NTFSReader(size:size,read:{offset,length in
            guard let data=reader(offset,length) else {throw NTFSReadError.io};return data
        })
        super.init()
    }
    @objc public var label:String {engine.label}
    @objc public var serial:UInt64 {engine.geometry.serial}
    @objc public var size:UInt64 {engine.geometry.bytes}
    private func operation<T>(_ body:()throws->T)throws->T {
        do {return try body()} catch {
            let code:Int32
            switch error {
            case NTFSReadError.missing:code=ENOENT
            case NTFSReadError.stale:code=ESTALE
            case NTFSReadError.unsupported:code=ENOTSUP
            default:code=EIO
            }
            throw NSError(domain:NSPOSIXErrorDomain,code:Int(code),userInfo:[NSLocalizedDescriptionKey:error.localizedDescription])
        }
    }
    @objc(attributesForReference:error:)
    public func attributes(_ reference:UInt64)throws->NSDictionary {
        try operation {
            let a=try engine.info(reference)
            return ["reference":a.reference,"id":a.reference & 0x0000ffffffffffff,"size":a.size,"directory":a.directory,"links":a.links] as NSDictionary
        }
    }
    @objc(entriesForReference:error:)
    public func entries(_ reference:UInt64)throws->[NSDictionary] {
        try operation {try engine.entries(reference).map{["name":$0.name,"reference":$0.reference,"directory":$0.directory] as NSDictionary}}
    }
    @objc(lookupInDirectory:name:error:)
    public func lookup(_ directory:UInt64,name:String)throws->NSDictionary {
        try operation {
            let reference=try engine.lookup(directory,name:name)
            guard let entry=try engine.entries(directory).first(where:{$0.reference==reference && (Array($0.name.utf16)==Array(name.utf16) || engine.folded($0.name)==engine.folded(name))}) else {throw NTFSReadError.stale}
            return ["name":entry.name,"reference":entry.reference] as NSDictionary
        }
    }
    @objc(readReference:offset:length:error:)
    public func read(_ reference:UInt64,offset:UInt64,length:Int)throws->Data {
        try operation {try engine.readFile(reference,offset:offset,length:length)}
    }
}
