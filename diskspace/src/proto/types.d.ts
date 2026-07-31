import * as $protobuf from "protobufjs";
import Long = require("long");

/**
 * Properties of a start_scan_request.
 * @deprecated Use start_scan_request.$Properties instead.
 */
export interface Istart_scan_request extends start_scan_request.$Properties {
}

/** Represents a start_scan_request. */
export class start_scan_request {

    /**
     * Constructs a new start_scan_request.
     * @param [properties] Properties to set
     */
    constructor(properties?: start_scan_request.$Properties);

    /** Unknown fields preserved while decoding when enabled */
    $unknowns?: Uint8Array[];

    /** start_scan_request path. */
    path: string;

    /**
     * Creates a new start_scan_request instance using the specified properties.
     * @param [properties] Properties to set
     * @returns start_scan_request instance
     */
    static create(properties: start_scan_request.$Shape): start_scan_request & start_scan_request.$Shape;
    static create(properties?: start_scan_request.$Properties): start_scan_request;

    /**
     * Encodes the specified start_scan_request message. Does not implicitly {@link start_scan_request.verify|verify} messages.
     * @param message start_scan_request message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encode(message: start_scan_request.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Encodes the specified start_scan_request message, length delimited. Does not implicitly {@link start_scan_request.verify|verify} messages.
     * @param message start_scan_request message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encodeDelimited(message: start_scan_request.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Decodes a start_scan_request message from the specified reader or buffer.
     * @param reader Reader or buffer to decode from
     * @param [length] Message length if known beforehand
     * @returns {start_scan_request & start_scan_request.$Shape} start_scan_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decode(reader: ($protobuf.Reader|Uint8Array), length?: number): start_scan_request & start_scan_request.$Shape;

    /**
     * Decodes a start_scan_request message from the specified reader or buffer, length delimited.
     * @param reader Reader or buffer to decode from
     * @returns {start_scan_request & start_scan_request.$Shape} start_scan_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decodeDelimited(reader: ($protobuf.Reader|Uint8Array)): start_scan_request & start_scan_request.$Shape;

    /**
     * Verifies a start_scan_request message.
     * @param message Plain object to verify
     * @returns `null` if valid, otherwise the reason why it is not
     */
    static verify(message: { [k: string]: any }): (string|null);

    /**
     * Creates a start_scan_request message from a plain object. Also converts values to their respective internal types.
     * @param object Plain object
     * @returns start_scan_request
     */
    static fromObject(object: { [k: string]: any }): start_scan_request;

    /**
     * Creates a plain object from a start_scan_request message. Also converts values to other types if specified.
     * @param message start_scan_request
     * @param [options] Conversion options
     * @returns Plain object
     */
    static toObject(message: start_scan_request, options?: $protobuf.IConversionOptions): { [k: string]: any };

    /**
     * Converts this start_scan_request to JSON.
     * @returns JSON object
     */
    toJSON(): { [k: string]: any };

    /**
     * Gets the type url for start_scan_request
     * @param [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns The type url
     */
    static getTypeUrl(prefix?: string): string;
}

export namespace start_scan_request {

    /** Properties of a start_scan_request. */
    interface $Properties {

        /** start_scan_request path */
        path?: (string|null);

        /** Unknown fields preserved while decoding when enabled */
        $unknowns?: Uint8Array[];
    }

    /** Shape of a start_scan_request. */
    type $Shape = start_scan_request.$Properties;
}

/**
 * Properties of a scan_ack.
 * @deprecated Use scan_ack.$Properties instead.
 */
export interface Iscan_ack extends scan_ack.$Properties {
}

/** Represents a scan_ack. */
export class scan_ack {

    /**
     * Constructs a new scan_ack.
     * @param [properties] Properties to set
     */
    constructor(properties?: scan_ack.$Properties);

    /** Unknown fields preserved while decoding when enabled */
    $unknowns?: Uint8Array[];

    /** scan_ack ok. */
    ok: boolean;

    /** scan_ack error. */
    error: string;

    /** scan_ack rootNodeId. */
    rootNodeId: number;

    /**
     * Creates a new scan_ack instance using the specified properties.
     * @param [properties] Properties to set
     * @returns scan_ack instance
     */
    static create(properties: scan_ack.$Shape): scan_ack & scan_ack.$Shape;
    static create(properties?: scan_ack.$Properties): scan_ack;

    /**
     * Encodes the specified scan_ack message. Does not implicitly {@link scan_ack.verify|verify} messages.
     * @param message scan_ack message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encode(message: scan_ack.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Encodes the specified scan_ack message, length delimited. Does not implicitly {@link scan_ack.verify|verify} messages.
     * @param message scan_ack message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encodeDelimited(message: scan_ack.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Decodes a scan_ack message from the specified reader or buffer.
     * @param reader Reader or buffer to decode from
     * @param [length] Message length if known beforehand
     * @returns {scan_ack & scan_ack.$Shape} scan_ack
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decode(reader: ($protobuf.Reader|Uint8Array), length?: number): scan_ack & scan_ack.$Shape;

    /**
     * Decodes a scan_ack message from the specified reader or buffer, length delimited.
     * @param reader Reader or buffer to decode from
     * @returns {scan_ack & scan_ack.$Shape} scan_ack
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decodeDelimited(reader: ($protobuf.Reader|Uint8Array)): scan_ack & scan_ack.$Shape;

    /**
     * Verifies a scan_ack message.
     * @param message Plain object to verify
     * @returns `null` if valid, otherwise the reason why it is not
     */
    static verify(message: { [k: string]: any }): (string|null);

    /**
     * Creates a scan_ack message from a plain object. Also converts values to their respective internal types.
     * @param object Plain object
     * @returns scan_ack
     */
    static fromObject(object: { [k: string]: any }): scan_ack;

    /**
     * Creates a plain object from a scan_ack message. Also converts values to other types if specified.
     * @param message scan_ack
     * @param [options] Conversion options
     * @returns Plain object
     */
    static toObject(message: scan_ack, options?: $protobuf.IConversionOptions): { [k: string]: any };

    /**
     * Converts this scan_ack to JSON.
     * @returns JSON object
     */
    toJSON(): { [k: string]: any };

    /**
     * Gets the type url for scan_ack
     * @param [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns The type url
     */
    static getTypeUrl(prefix?: string): string;
}

export namespace scan_ack {

    /** Properties of a scan_ack. */
    interface $Properties {

        /** scan_ack ok */
        ok?: (boolean|null);

        /** scan_ack error */
        error?: (string|null);

        /** scan_ack rootNodeId */
        rootNodeId?: (number|null);

        /** Unknown fields preserved while decoding when enabled */
        $unknowns?: Uint8Array[];
    }

    /** Shape of a scan_ack. */
    type $Shape = scan_ack.$Properties;
}

/**
 * Properties of a scan_progress.
 * @deprecated Use scan_progress.$Properties instead.
 */
export interface Iscan_progress extends scan_progress.$Properties {
}

/** Represents a scan_progress. */
export class scan_progress {

    /**
     * Constructs a new scan_progress.
     * @param [properties] Properties to set
     */
    constructor(properties?: scan_progress.$Properties);

    /** Unknown fields preserved while decoding when enabled */
    $unknowns?: Uint8Array[];

    /** scan_progress done. */
    done: boolean;

    /** scan_progress filesScanned. */
    filesScanned: number;

    /** scan_progress dirsScanned. */
    dirsScanned: number;

    /** scan_progress bytesScanned. */
    bytesScanned: (number|Long);

    /** scan_progress currentPath. */
    currentPath: string;

    /**
     * Creates a new scan_progress instance using the specified properties.
     * @param [properties] Properties to set
     * @returns scan_progress instance
     */
    static create(properties: scan_progress.$Shape): scan_progress & scan_progress.$Shape;
    static create(properties?: scan_progress.$Properties): scan_progress;

    /**
     * Encodes the specified scan_progress message. Does not implicitly {@link scan_progress.verify|verify} messages.
     * @param message scan_progress message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encode(message: scan_progress.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Encodes the specified scan_progress message, length delimited. Does not implicitly {@link scan_progress.verify|verify} messages.
     * @param message scan_progress message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encodeDelimited(message: scan_progress.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Decodes a scan_progress message from the specified reader or buffer.
     * @param reader Reader or buffer to decode from
     * @param [length] Message length if known beforehand
     * @returns {scan_progress & scan_progress.$Shape} scan_progress
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decode(reader: ($protobuf.Reader|Uint8Array), length?: number): scan_progress & scan_progress.$Shape;

    /**
     * Decodes a scan_progress message from the specified reader or buffer, length delimited.
     * @param reader Reader or buffer to decode from
     * @returns {scan_progress & scan_progress.$Shape} scan_progress
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decodeDelimited(reader: ($protobuf.Reader|Uint8Array)): scan_progress & scan_progress.$Shape;

    /**
     * Verifies a scan_progress message.
     * @param message Plain object to verify
     * @returns `null` if valid, otherwise the reason why it is not
     */
    static verify(message: { [k: string]: any }): (string|null);

    /**
     * Creates a scan_progress message from a plain object. Also converts values to their respective internal types.
     * @param object Plain object
     * @returns scan_progress
     */
    static fromObject(object: { [k: string]: any }): scan_progress;

    /**
     * Creates a plain object from a scan_progress message. Also converts values to other types if specified.
     * @param message scan_progress
     * @param [options] Conversion options
     * @returns Plain object
     */
    static toObject(message: scan_progress, options?: $protobuf.IConversionOptions): { [k: string]: any };

    /**
     * Converts this scan_progress to JSON.
     * @returns JSON object
     */
    toJSON(): { [k: string]: any };

    /**
     * Gets the type url for scan_progress
     * @param [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns The type url
     */
    static getTypeUrl(prefix?: string): string;
}

export namespace scan_progress {

    /** Properties of a scan_progress. */
    interface $Properties {

        /** scan_progress done */
        done?: (boolean|null);

        /** scan_progress filesScanned */
        filesScanned?: (number|null);

        /** scan_progress dirsScanned */
        dirsScanned?: (number|null);

        /** scan_progress bytesScanned */
        bytesScanned?: (number|Long|null);

        /** scan_progress currentPath */
        currentPath?: (string|null);

        /** Unknown fields preserved while decoding when enabled */
        $unknowns?: Uint8Array[];
    }

    /** Shape of a scan_progress. */
    type $Shape = scan_progress.$Properties;
}

/**
 * Properties of a get_tree_node_request.
 * @deprecated Use get_tree_node_request.$Properties instead.
 */
export interface Iget_tree_node_request extends get_tree_node_request.$Properties {
}

/** Represents a get_tree_node_request. */
export class get_tree_node_request {

    /**
     * Constructs a new get_tree_node_request.
     * @param [properties] Properties to set
     */
    constructor(properties?: get_tree_node_request.$Properties);

    /** Unknown fields preserved while decoding when enabled */
    $unknowns?: Uint8Array[];

    /** get_tree_node_request nodeId. */
    nodeId: number;

    /**
     * Creates a new get_tree_node_request instance using the specified properties.
     * @param [properties] Properties to set
     * @returns get_tree_node_request instance
     */
    static create(properties: get_tree_node_request.$Shape): get_tree_node_request & get_tree_node_request.$Shape;
    static create(properties?: get_tree_node_request.$Properties): get_tree_node_request;

    /**
     * Encodes the specified get_tree_node_request message. Does not implicitly {@link get_tree_node_request.verify|verify} messages.
     * @param message get_tree_node_request message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encode(message: get_tree_node_request.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Encodes the specified get_tree_node_request message, length delimited. Does not implicitly {@link get_tree_node_request.verify|verify} messages.
     * @param message get_tree_node_request message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encodeDelimited(message: get_tree_node_request.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Decodes a get_tree_node_request message from the specified reader or buffer.
     * @param reader Reader or buffer to decode from
     * @param [length] Message length if known beforehand
     * @returns {get_tree_node_request & get_tree_node_request.$Shape} get_tree_node_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decode(reader: ($protobuf.Reader|Uint8Array), length?: number): get_tree_node_request & get_tree_node_request.$Shape;

    /**
     * Decodes a get_tree_node_request message from the specified reader or buffer, length delimited.
     * @param reader Reader or buffer to decode from
     * @returns {get_tree_node_request & get_tree_node_request.$Shape} get_tree_node_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decodeDelimited(reader: ($protobuf.Reader|Uint8Array)): get_tree_node_request & get_tree_node_request.$Shape;

    /**
     * Verifies a get_tree_node_request message.
     * @param message Plain object to verify
     * @returns `null` if valid, otherwise the reason why it is not
     */
    static verify(message: { [k: string]: any }): (string|null);

    /**
     * Creates a get_tree_node_request message from a plain object. Also converts values to their respective internal types.
     * @param object Plain object
     * @returns get_tree_node_request
     */
    static fromObject(object: { [k: string]: any }): get_tree_node_request;

    /**
     * Creates a plain object from a get_tree_node_request message. Also converts values to other types if specified.
     * @param message get_tree_node_request
     * @param [options] Conversion options
     * @returns Plain object
     */
    static toObject(message: get_tree_node_request, options?: $protobuf.IConversionOptions): { [k: string]: any };

    /**
     * Converts this get_tree_node_request to JSON.
     * @returns JSON object
     */
    toJSON(): { [k: string]: any };

    /**
     * Gets the type url for get_tree_node_request
     * @param [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns The type url
     */
    static getTypeUrl(prefix?: string): string;
}

export namespace get_tree_node_request {

    /** Properties of a get_tree_node_request. */
    interface $Properties {

        /** get_tree_node_request nodeId */
        nodeId?: (number|null);

        /** Unknown fields preserved while decoding when enabled */
        $unknowns?: Uint8Array[];
    }

    /** Shape of a get_tree_node_request. */
    type $Shape = get_tree_node_request.$Properties;
}

/**
 * Properties of a tree_node_child.
 * @deprecated Use tree_node_child.$Properties instead.
 */
export interface Itree_node_child extends tree_node_child.$Properties {
}

/** Represents a tree_node_child. */
export class tree_node_child {

    /**
     * Constructs a new tree_node_child.
     * @param [properties] Properties to set
     */
    constructor(properties?: tree_node_child.$Properties);

    /** Unknown fields preserved while decoding when enabled */
    $unknowns?: Uint8Array[];

    /** tree_node_child nodeId. */
    nodeId: number;

    /** tree_node_child name. */
    name: string;

    /** tree_node_child size. */
    size: (number|Long);

    /** tree_node_child isDir. */
    isDir: boolean;

    /** tree_node_child isSymlink. */
    isSymlink: boolean;

    /** tree_node_child complete. */
    complete: boolean;

    /** tree_node_child isAggregate. */
    isAggregate: boolean;

    /**
     * Creates a new tree_node_child instance using the specified properties.
     * @param [properties] Properties to set
     * @returns tree_node_child instance
     */
    static create(properties: tree_node_child.$Shape): tree_node_child & tree_node_child.$Shape;
    static create(properties?: tree_node_child.$Properties): tree_node_child;

    /**
     * Encodes the specified tree_node_child message. Does not implicitly {@link tree_node_child.verify|verify} messages.
     * @param message tree_node_child message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encode(message: tree_node_child.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Encodes the specified tree_node_child message, length delimited. Does not implicitly {@link tree_node_child.verify|verify} messages.
     * @param message tree_node_child message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encodeDelimited(message: tree_node_child.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Decodes a tree_node_child message from the specified reader or buffer.
     * @param reader Reader or buffer to decode from
     * @param [length] Message length if known beforehand
     * @returns {tree_node_child & tree_node_child.$Shape} tree_node_child
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decode(reader: ($protobuf.Reader|Uint8Array), length?: number): tree_node_child & tree_node_child.$Shape;

    /**
     * Decodes a tree_node_child message from the specified reader or buffer, length delimited.
     * @param reader Reader or buffer to decode from
     * @returns {tree_node_child & tree_node_child.$Shape} tree_node_child
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decodeDelimited(reader: ($protobuf.Reader|Uint8Array)): tree_node_child & tree_node_child.$Shape;

    /**
     * Verifies a tree_node_child message.
     * @param message Plain object to verify
     * @returns `null` if valid, otherwise the reason why it is not
     */
    static verify(message: { [k: string]: any }): (string|null);

    /**
     * Creates a tree_node_child message from a plain object. Also converts values to their respective internal types.
     * @param object Plain object
     * @returns tree_node_child
     */
    static fromObject(object: { [k: string]: any }): tree_node_child;

    /**
     * Creates a plain object from a tree_node_child message. Also converts values to other types if specified.
     * @param message tree_node_child
     * @param [options] Conversion options
     * @returns Plain object
     */
    static toObject(message: tree_node_child, options?: $protobuf.IConversionOptions): { [k: string]: any };

    /**
     * Converts this tree_node_child to JSON.
     * @returns JSON object
     */
    toJSON(): { [k: string]: any };

    /**
     * Gets the type url for tree_node_child
     * @param [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns The type url
     */
    static getTypeUrl(prefix?: string): string;
}

export namespace tree_node_child {

    /** Properties of a tree_node_child. */
    interface $Properties {

        /** tree_node_child nodeId */
        nodeId?: (number|null);

        /** tree_node_child name */
        name?: (string|null);

        /** tree_node_child size */
        size?: (number|Long|null);

        /** tree_node_child isDir */
        isDir?: (boolean|null);

        /** tree_node_child isSymlink */
        isSymlink?: (boolean|null);

        /** tree_node_child complete */
        complete?: (boolean|null);

        /** tree_node_child isAggregate */
        isAggregate?: (boolean|null);

        /** Unknown fields preserved while decoding when enabled */
        $unknowns?: Uint8Array[];
    }

    /** Shape of a tree_node_child. */
    type $Shape = tree_node_child.$Properties;
}

/**
 * Properties of a tree_node_children.
 * @deprecated Use tree_node_children.$Properties instead.
 */
export interface Itree_node_children extends tree_node_children.$Properties {
}

/** Represents a tree_node_children. */
export class tree_node_children {

    /**
     * Constructs a new tree_node_children.
     * @param [properties] Properties to set
     */
    constructor(properties?: tree_node_children.$Properties);

    /** Unknown fields preserved while decoding when enabled */
    $unknowns?: Uint8Array[];

    /** tree_node_children ok. */
    ok: boolean;

    /** tree_node_children error. */
    error: string;

    /** tree_node_children children. */
    children: tree_node_child.$Properties[];

    /** tree_node_children totalChildCount. */
    totalChildCount: number;

    /**
     * Creates a new tree_node_children instance using the specified properties.
     * @param [properties] Properties to set
     * @returns tree_node_children instance
     */
    static create(properties: tree_node_children.$Shape): tree_node_children & tree_node_children.$Shape;
    static create(properties?: tree_node_children.$Properties): tree_node_children;

    /**
     * Encodes the specified tree_node_children message. Does not implicitly {@link tree_node_children.verify|verify} messages.
     * @param message tree_node_children message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encode(message: tree_node_children.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Encodes the specified tree_node_children message, length delimited. Does not implicitly {@link tree_node_children.verify|verify} messages.
     * @param message tree_node_children message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encodeDelimited(message: tree_node_children.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Decodes a tree_node_children message from the specified reader or buffer.
     * @param reader Reader or buffer to decode from
     * @param [length] Message length if known beforehand
     * @returns {tree_node_children & tree_node_children.$Shape} tree_node_children
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decode(reader: ($protobuf.Reader|Uint8Array), length?: number): tree_node_children & tree_node_children.$Shape;

    /**
     * Decodes a tree_node_children message from the specified reader or buffer, length delimited.
     * @param reader Reader or buffer to decode from
     * @returns {tree_node_children & tree_node_children.$Shape} tree_node_children
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decodeDelimited(reader: ($protobuf.Reader|Uint8Array)): tree_node_children & tree_node_children.$Shape;

    /**
     * Verifies a tree_node_children message.
     * @param message Plain object to verify
     * @returns `null` if valid, otherwise the reason why it is not
     */
    static verify(message: { [k: string]: any }): (string|null);

    /**
     * Creates a tree_node_children message from a plain object. Also converts values to their respective internal types.
     * @param object Plain object
     * @returns tree_node_children
     */
    static fromObject(object: { [k: string]: any }): tree_node_children;

    /**
     * Creates a plain object from a tree_node_children message. Also converts values to other types if specified.
     * @param message tree_node_children
     * @param [options] Conversion options
     * @returns Plain object
     */
    static toObject(message: tree_node_children, options?: $protobuf.IConversionOptions): { [k: string]: any };

    /**
     * Converts this tree_node_children to JSON.
     * @returns JSON object
     */
    toJSON(): { [k: string]: any };

    /**
     * Gets the type url for tree_node_children
     * @param [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns The type url
     */
    static getTypeUrl(prefix?: string): string;
}

export namespace tree_node_children {

    /** Properties of a tree_node_children. */
    interface $Properties {

        /** tree_node_children ok */
        ok?: (boolean|null);

        /** tree_node_children error */
        error?: (string|null);

        /** tree_node_children children */
        children?: (tree_node_child.$Properties[]|null);

        /** tree_node_children totalChildCount */
        totalChildCount?: (number|null);

        /** Unknown fields preserved while decoding when enabled */
        $unknowns?: Uint8Array[];
    }

    /** Shape of a tree_node_children. */
    type $Shape = tree_node_children.$Properties;
}

/**
 * Properties of a get_node_path_request.
 * @deprecated Use get_node_path_request.$Properties instead.
 */
export interface Iget_node_path_request extends get_node_path_request.$Properties {
}

/** Represents a get_node_path_request. */
export class get_node_path_request {

    /**
     * Constructs a new get_node_path_request.
     * @param [properties] Properties to set
     */
    constructor(properties?: get_node_path_request.$Properties);

    /** Unknown fields preserved while decoding when enabled */
    $unknowns?: Uint8Array[];

    /** get_node_path_request nodeId. */
    nodeId: number;

    /**
     * Creates a new get_node_path_request instance using the specified properties.
     * @param [properties] Properties to set
     * @returns get_node_path_request instance
     */
    static create(properties: get_node_path_request.$Shape): get_node_path_request & get_node_path_request.$Shape;
    static create(properties?: get_node_path_request.$Properties): get_node_path_request;

    /**
     * Encodes the specified get_node_path_request message. Does not implicitly {@link get_node_path_request.verify|verify} messages.
     * @param message get_node_path_request message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encode(message: get_node_path_request.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Encodes the specified get_node_path_request message, length delimited. Does not implicitly {@link get_node_path_request.verify|verify} messages.
     * @param message get_node_path_request message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encodeDelimited(message: get_node_path_request.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Decodes a get_node_path_request message from the specified reader or buffer.
     * @param reader Reader or buffer to decode from
     * @param [length] Message length if known beforehand
     * @returns {get_node_path_request & get_node_path_request.$Shape} get_node_path_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decode(reader: ($protobuf.Reader|Uint8Array), length?: number): get_node_path_request & get_node_path_request.$Shape;

    /**
     * Decodes a get_node_path_request message from the specified reader or buffer, length delimited.
     * @param reader Reader or buffer to decode from
     * @returns {get_node_path_request & get_node_path_request.$Shape} get_node_path_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decodeDelimited(reader: ($protobuf.Reader|Uint8Array)): get_node_path_request & get_node_path_request.$Shape;

    /**
     * Verifies a get_node_path_request message.
     * @param message Plain object to verify
     * @returns `null` if valid, otherwise the reason why it is not
     */
    static verify(message: { [k: string]: any }): (string|null);

    /**
     * Creates a get_node_path_request message from a plain object. Also converts values to their respective internal types.
     * @param object Plain object
     * @returns get_node_path_request
     */
    static fromObject(object: { [k: string]: any }): get_node_path_request;

    /**
     * Creates a plain object from a get_node_path_request message. Also converts values to other types if specified.
     * @param message get_node_path_request
     * @param [options] Conversion options
     * @returns Plain object
     */
    static toObject(message: get_node_path_request, options?: $protobuf.IConversionOptions): { [k: string]: any };

    /**
     * Converts this get_node_path_request to JSON.
     * @returns JSON object
     */
    toJSON(): { [k: string]: any };

    /**
     * Gets the type url for get_node_path_request
     * @param [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns The type url
     */
    static getTypeUrl(prefix?: string): string;
}

export namespace get_node_path_request {

    /** Properties of a get_node_path_request. */
    interface $Properties {

        /** get_node_path_request nodeId */
        nodeId?: (number|null);

        /** Unknown fields preserved while decoding when enabled */
        $unknowns?: Uint8Array[];
    }

    /** Shape of a get_node_path_request. */
    type $Shape = get_node_path_request.$Properties;
}

/**
 * Properties of a node_path_result.
 * @deprecated Use node_path_result.$Properties instead.
 */
export interface Inode_path_result extends node_path_result.$Properties {
}

/** Represents a node_path_result. */
export class node_path_result {

    /**
     * Constructs a new node_path_result.
     * @param [properties] Properties to set
     */
    constructor(properties?: node_path_result.$Properties);

    /** Unknown fields preserved while decoding when enabled */
    $unknowns?: Uint8Array[];

    /** node_path_result ok. */
    ok: boolean;

    /** node_path_result path. */
    path: string;

    /**
     * Creates a new node_path_result instance using the specified properties.
     * @param [properties] Properties to set
     * @returns node_path_result instance
     */
    static create(properties: node_path_result.$Shape): node_path_result & node_path_result.$Shape;
    static create(properties?: node_path_result.$Properties): node_path_result;

    /**
     * Encodes the specified node_path_result message. Does not implicitly {@link node_path_result.verify|verify} messages.
     * @param message node_path_result message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encode(message: node_path_result.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Encodes the specified node_path_result message, length delimited. Does not implicitly {@link node_path_result.verify|verify} messages.
     * @param message node_path_result message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encodeDelimited(message: node_path_result.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Decodes a node_path_result message from the specified reader or buffer.
     * @param reader Reader or buffer to decode from
     * @param [length] Message length if known beforehand
     * @returns {node_path_result & node_path_result.$Shape} node_path_result
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decode(reader: ($protobuf.Reader|Uint8Array), length?: number): node_path_result & node_path_result.$Shape;

    /**
     * Decodes a node_path_result message from the specified reader or buffer, length delimited.
     * @param reader Reader or buffer to decode from
     * @returns {node_path_result & node_path_result.$Shape} node_path_result
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decodeDelimited(reader: ($protobuf.Reader|Uint8Array)): node_path_result & node_path_result.$Shape;

    /**
     * Verifies a node_path_result message.
     * @param message Plain object to verify
     * @returns `null` if valid, otherwise the reason why it is not
     */
    static verify(message: { [k: string]: any }): (string|null);

    /**
     * Creates a node_path_result message from a plain object. Also converts values to their respective internal types.
     * @param object Plain object
     * @returns node_path_result
     */
    static fromObject(object: { [k: string]: any }): node_path_result;

    /**
     * Creates a plain object from a node_path_result message. Also converts values to other types if specified.
     * @param message node_path_result
     * @param [options] Conversion options
     * @returns Plain object
     */
    static toObject(message: node_path_result, options?: $protobuf.IConversionOptions): { [k: string]: any };

    /**
     * Converts this node_path_result to JSON.
     * @returns JSON object
     */
    toJSON(): { [k: string]: any };

    /**
     * Gets the type url for node_path_result
     * @param [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns The type url
     */
    static getTypeUrl(prefix?: string): string;
}

export namespace node_path_result {

    /** Properties of a node_path_result. */
    interface $Properties {

        /** node_path_result ok */
        ok?: (boolean|null);

        /** node_path_result path */
        path?: (string|null);

        /** Unknown fields preserved while decoding when enabled */
        $unknowns?: Uint8Array[];
    }

    /** Shape of a node_path_result. */
    type $Shape = node_path_result.$Properties;
}

/**
 * Properties of a path_request.
 * @deprecated Use path_request.$Properties instead.
 */
export interface Ipath_request extends path_request.$Properties {
}

/** Represents a path_request. */
export class path_request {

    /**
     * Constructs a new path_request.
     * @param [properties] Properties to set
     */
    constructor(properties?: path_request.$Properties);

    /** Unknown fields preserved while decoding when enabled */
    $unknowns?: Uint8Array[];

    /** path_request path. */
    path: string;

    /**
     * Creates a new path_request instance using the specified properties.
     * @param [properties] Properties to set
     * @returns path_request instance
     */
    static create(properties: path_request.$Shape): path_request & path_request.$Shape;
    static create(properties?: path_request.$Properties): path_request;

    /**
     * Encodes the specified path_request message. Does not implicitly {@link path_request.verify|verify} messages.
     * @param message path_request message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encode(message: path_request.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Encodes the specified path_request message, length delimited. Does not implicitly {@link path_request.verify|verify} messages.
     * @param message path_request message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encodeDelimited(message: path_request.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Decodes a path_request message from the specified reader or buffer.
     * @param reader Reader or buffer to decode from
     * @param [length] Message length if known beforehand
     * @returns {path_request & path_request.$Shape} path_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decode(reader: ($protobuf.Reader|Uint8Array), length?: number): path_request & path_request.$Shape;

    /**
     * Decodes a path_request message from the specified reader or buffer, length delimited.
     * @param reader Reader or buffer to decode from
     * @returns {path_request & path_request.$Shape} path_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decodeDelimited(reader: ($protobuf.Reader|Uint8Array)): path_request & path_request.$Shape;

    /**
     * Verifies a path_request message.
     * @param message Plain object to verify
     * @returns `null` if valid, otherwise the reason why it is not
     */
    static verify(message: { [k: string]: any }): (string|null);

    /**
     * Creates a path_request message from a plain object. Also converts values to their respective internal types.
     * @param object Plain object
     * @returns path_request
     */
    static fromObject(object: { [k: string]: any }): path_request;

    /**
     * Creates a plain object from a path_request message. Also converts values to other types if specified.
     * @param message path_request
     * @param [options] Conversion options
     * @returns Plain object
     */
    static toObject(message: path_request, options?: $protobuf.IConversionOptions): { [k: string]: any };

    /**
     * Converts this path_request to JSON.
     * @returns JSON object
     */
    toJSON(): { [k: string]: any };

    /**
     * Gets the type url for path_request
     * @param [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns The type url
     */
    static getTypeUrl(prefix?: string): string;
}

export namespace path_request {

    /** Properties of a path_request. */
    interface $Properties {

        /** path_request path */
        path?: (string|null);

        /** Unknown fields preserved while decoding when enabled */
        $unknowns?: Uint8Array[];
    }

    /** Shape of a path_request. */
    type $Shape = path_request.$Properties;
}

/**
 * Properties of an op_result.
 * @deprecated Use op_result.$Properties instead.
 */
export interface Iop_result extends op_result.$Properties {
}

/** Represents an op_result. */
export class op_result {

    /**
     * Constructs a new op_result.
     * @param [properties] Properties to set
     */
    constructor(properties?: op_result.$Properties);

    /** Unknown fields preserved while decoding when enabled */
    $unknowns?: Uint8Array[];

    /** op_result ok. */
    ok: boolean;

    /** op_result error. */
    error: string;

    /**
     * Creates a new op_result instance using the specified properties.
     * @param [properties] Properties to set
     * @returns op_result instance
     */
    static create(properties: op_result.$Shape): op_result & op_result.$Shape;
    static create(properties?: op_result.$Properties): op_result;

    /**
     * Encodes the specified op_result message. Does not implicitly {@link op_result.verify|verify} messages.
     * @param message op_result message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encode(message: op_result.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Encodes the specified op_result message, length delimited. Does not implicitly {@link op_result.verify|verify} messages.
     * @param message op_result message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encodeDelimited(message: op_result.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Decodes an op_result message from the specified reader or buffer.
     * @param reader Reader or buffer to decode from
     * @param [length] Message length if known beforehand
     * @returns {op_result & op_result.$Shape} op_result
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decode(reader: ($protobuf.Reader|Uint8Array), length?: number): op_result & op_result.$Shape;

    /**
     * Decodes an op_result message from the specified reader or buffer, length delimited.
     * @param reader Reader or buffer to decode from
     * @returns {op_result & op_result.$Shape} op_result
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decodeDelimited(reader: ($protobuf.Reader|Uint8Array)): op_result & op_result.$Shape;

    /**
     * Verifies an op_result message.
     * @param message Plain object to verify
     * @returns `null` if valid, otherwise the reason why it is not
     */
    static verify(message: { [k: string]: any }): (string|null);

    /**
     * Creates an op_result message from a plain object. Also converts values to their respective internal types.
     * @param object Plain object
     * @returns op_result
     */
    static fromObject(object: { [k: string]: any }): op_result;

    /**
     * Creates a plain object from an op_result message. Also converts values to other types if specified.
     * @param message op_result
     * @param [options] Conversion options
     * @returns Plain object
     */
    static toObject(message: op_result, options?: $protobuf.IConversionOptions): { [k: string]: any };

    /**
     * Converts this op_result to JSON.
     * @returns JSON object
     */
    toJSON(): { [k: string]: any };

    /**
     * Gets the type url for op_result
     * @param [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns The type url
     */
    static getTypeUrl(prefix?: string): string;
}

export namespace op_result {

    /** Properties of an op_result. */
    interface $Properties {

        /** op_result ok */
        ok?: (boolean|null);

        /** op_result error */
        error?: (string|null);

        /** Unknown fields preserved while decoding when enabled */
        $unknowns?: Uint8Array[];
    }

    /** Shape of an op_result. */
    type $Shape = op_result.$Properties;
}

/**
 * Properties of a pick_folder_result.
 * @deprecated Use pick_folder_result.$Properties instead.
 */
export interface Ipick_folder_result extends pick_folder_result.$Properties {
}

/** Represents a pick_folder_result. */
export class pick_folder_result {

    /**
     * Constructs a new pick_folder_result.
     * @param [properties] Properties to set
     */
    constructor(properties?: pick_folder_result.$Properties);

    /** Unknown fields preserved while decoding when enabled */
    $unknowns?: Uint8Array[];

    /** pick_folder_result result. */
    result: pick_folder_result.status;

    /** pick_folder_result path. */
    path: string;

    /** pick_folder_result error. */
    error: string;

    /**
     * Creates a new pick_folder_result instance using the specified properties.
     * @param [properties] Properties to set
     * @returns pick_folder_result instance
     */
    static create(properties: pick_folder_result.$Shape): pick_folder_result & pick_folder_result.$Shape;
    static create(properties?: pick_folder_result.$Properties): pick_folder_result;

    /**
     * Encodes the specified pick_folder_result message. Does not implicitly {@link pick_folder_result.verify|verify} messages.
     * @param message pick_folder_result message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encode(message: pick_folder_result.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Encodes the specified pick_folder_result message, length delimited. Does not implicitly {@link pick_folder_result.verify|verify} messages.
     * @param message pick_folder_result message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    static encodeDelimited(message: pick_folder_result.$Properties, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Decodes a pick_folder_result message from the specified reader or buffer.
     * @param reader Reader or buffer to decode from
     * @param [length] Message length if known beforehand
     * @returns {pick_folder_result & pick_folder_result.$Shape} pick_folder_result
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decode(reader: ($protobuf.Reader|Uint8Array), length?: number): pick_folder_result & pick_folder_result.$Shape;

    /**
     * Decodes a pick_folder_result message from the specified reader or buffer, length delimited.
     * @param reader Reader or buffer to decode from
     * @returns {pick_folder_result & pick_folder_result.$Shape} pick_folder_result
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    static decodeDelimited(reader: ($protobuf.Reader|Uint8Array)): pick_folder_result & pick_folder_result.$Shape;

    /**
     * Verifies a pick_folder_result message.
     * @param message Plain object to verify
     * @returns `null` if valid, otherwise the reason why it is not
     */
    static verify(message: { [k: string]: any }): (string|null);

    /**
     * Creates a pick_folder_result message from a plain object. Also converts values to their respective internal types.
     * @param object Plain object
     * @returns pick_folder_result
     */
    static fromObject(object: { [k: string]: any }): pick_folder_result;

    /**
     * Creates a plain object from a pick_folder_result message. Also converts values to other types if specified.
     * @param message pick_folder_result
     * @param [options] Conversion options
     * @returns Plain object
     */
    static toObject(message: pick_folder_result, options?: $protobuf.IConversionOptions): { [k: string]: any };

    /**
     * Converts this pick_folder_result to JSON.
     * @returns JSON object
     */
    toJSON(): { [k: string]: any };

    /**
     * Gets the type url for pick_folder_result
     * @param [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns The type url
     */
    static getTypeUrl(prefix?: string): string;
}

export namespace pick_folder_result {

    /** Properties of a pick_folder_result. */
    interface $Properties {

        /** pick_folder_result result */
        result?: (pick_folder_result.status|null);

        /** pick_folder_result path */
        path?: (string|null);

        /** pick_folder_result error */
        error?: (string|null);

        /** Unknown fields preserved while decoding when enabled */
        $unknowns?: Uint8Array[];
    }

    /** Shape of a pick_folder_result. */
    type $Shape = pick_folder_result.$Properties;

    /** status enum. */
    enum status {

        /** OK value */
        OK = 0,

        /** CANCELLED value */
        CANCELLED = 1,

        /** UNAVAILABLE value */
        UNAVAILABLE = 2,

        /** ERROR value */
        ERROR = 3
    }
}
