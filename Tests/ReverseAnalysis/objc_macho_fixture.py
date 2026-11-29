#!/usr/bin/env python3
"""自有 Mach-O 元数据夹具：合成相对方法、链式指针与容量边界，不含可执行代码。"""
import struct


def image(count=2, small=False, direct=False, chain_format=None, arch='arm64', name_length=12):
    data = bytearray(1024)
    pointers = {}
    base = 0x100000000

    def allocate(size, alignment=8):
        data.extend(b'\0' * (-len(data) % alignment))
        offset = len(data)
        data.extend(b'\0' * size)
        return offset

    def string(text):
        encoded = text.encode() + b'\0'
        offset = allocate(len(encoded), 1)
        data[offset:offset + len(encoded)] = encoded
        return offset

    def pointer(offset, target, bind=False):
        struct.pack_into('<Q', data, offset, 0 if bind else base + target)
        pointers[offset] = (target, bind)

    class_list = allocate(8)
    cls = allocate(40)
    ro = allocate(72)
    name = string('RASynthetic')
    encoding = string('v16@0:8')
    stride = 12 if small else 24
    methods = allocate(8 + count * stride)
    flags = stride | (0x80000000 if small else 0) | (0x40000000 if direct else 0)
    struct.pack_into('<II', data, methods, flags, count)
    for index in range(count):
        item = methods + 8 + index * stride
        selector = string('m%05d_' % index + 'x' * name_length)
        if small:
            if not direct:
                reference = allocate(8)
                pointer(reference, selector)
                selector = reference
            struct.pack_into('<iii', data, item, selector - item, encoding - item - 4, 0)
        else:
            pointer(item, selector)
            pointer(item + 8, encoding)
    pointer(class_list, cls)
    pointer(cls + 32, ro)
    pointer(ro + 24, name)
    pointer(ro + 32, methods)
    if chain_format is not None:
        pointer(cls + 8, 0, bind=True)
        pages = (len(data) + 16383) // 16384
        starts = [0xffff] * pages
        grouped = {}
        for location in sorted(pointers):
            grouped.setdefault(location // 16384, []).append(location)
        for page, locations in grouped.items():
            starts[page] = locations[0] % 16384
            for index, location in enumerate(locations):
                target, bind = pointers[location]
                stride_bytes = 4 if chain_format in (2, 6) else 8
                next_delta = (locations[index + 1] - location) // stride_bytes if index + 1 < len(locations) else 0
                if chain_format in (2, 6):
                    raw = (1 << 63) if bind else (base + target if chain_format == 2 else target)
                elif bind:
                    raw = (1 << 63) | (1 << 62)
                elif index % 2:
                    raw = base + target if chain_format == 1 else target
                else:
                    raw = (1 << 63) | target
                raw |= next_delta << 51
                struct.pack_into('<Q', data, location, raw)
        fixup_offset = allocate(0)
        segment_info = struct.pack('<IHHQIH', 22 + 2 * pages, 16384, chain_format, 0, 0, pages) + struct.pack('<' + 'H' * pages, *starts)
        imports_offset = 28 + 8 + len(segment_info)
        symbols_offset = imports_offset + 4
        payload = struct.pack('<7I', 0, 28, imports_offset, symbols_offset, 1, 1, 0)
        payload += struct.pack('<II', 1, 8) + segment_info + struct.pack('<I', 1) + b'_OBJC_CLASS_$_NSObject\0'
        data += payload
    else:
        fixup_offset = 0
        payload = b''
    command_size = 152 + (16 if chain_format is not None else 0)
    struct.pack_into('<8I', data, 0, 0xfeedfacf, 0x100000c, 2 if arch == 'arm64e' else 0, 6, 2 if chain_format is not None else 1, command_size, 0, 0)
    vm_size = (len(data) + 16383) & ~16383
    struct.pack_into('<II16sQQQQiiII', data, 32, 0x19, 152, b'__DATA', base, vm_size, 0, len(data), 7, 3, 1, 0)
    struct.pack_into('<16s16sQQIIIIIIII', data, 104, b'__objc_classlist', b'__DATA', base + class_list, 8, class_list, 3, 0, 0, 0, 0, 0, 0)
    if chain_format is not None:
        struct.pack_into('<IIII', data, 184, 0x80000034, 16, fixup_offset, len(payload))
    return bytes(data), {'class_list': class_list, 'class': cls, 'ro': ro, 'methods': methods, 'fixups': fixup_offset}
