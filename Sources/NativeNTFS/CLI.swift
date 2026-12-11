// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
@main struct NativeNTFSCLI {
    static func main() {
        do {
            let a=CommandLine.arguments
            guard a.count>=3,["info","list","extract"].contains(a[1]) else {throw NTFSReadError.unsupported("команды: info IMAGE | list IMAGE /путь | extract IMAGE /файл OUTPUT")}
            let image=try NTFSImage(path:a[2]),reader=try image.reader(),encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
            switch a[1] {
            case "info":
                let info:[String:Any] = ["engine":"MountBridge Native NTFS","readOnly":true,"label":reader.label,"bytes":reader.geometry.bytes,"serial":String(reader.geometry.serial,radix:16),"dirty":reader.dirty,"macFUSE":false,"ntfs3g":false]
                let data=try JSONSerialization.data(withJSONObject:info,options:[.prettyPrinted,.sortedKeys]);print(String(decoding:data,as:UTF8.self))
            case "list":
                let ref=try reader.resolve(a.count>3 ? a[3] : "/")
                print(String(decoding:try encoder.encode(reader.entries(ref)),as:UTF8.self))
            default:
                guard a.count==5 else {throw NTFSReadError.unsupported("extract IMAGE /файл OUTPUT")}
                try ntfsExtract(reader,reference:reader.resolve(a[3]),to:a[4]);print("Файл сохранён: "+a[4])
            }
        } catch {fputs("MountBridge Native NTFS: \(error.localizedDescription)\n",stderr);exit(1)}
    }
}
