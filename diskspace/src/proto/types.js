/*eslint-disable block-scoped-var, id-length, no-control-regex, no-magic-numbers, no-mixed-operators, no-prototype-builtins, no-redeclare, no-shadow, no-var, sort-vars, default-case, jsdoc/require-param*/
import $protobuf from "protobufjs/minimal.js";

// Common aliases
const $Reader = $protobuf.Reader, $Writer = $protobuf.Writer, $util = $protobuf.util;
const $Object = $util.global.Object, $undefined = $util.global.undefined, $Error = $util.global.Error, $TypeError = $util.global.TypeError, $String = $util.global.String, $Boolean = $util.global.Boolean, $Number = $util.global.Number, $parseInt = $util.global.parseInt, $BigInt = $util.global.BigInt, $Array = $util.global.Array;

// Exported root namespace
const $root = $protobuf.roots["default"] || ($protobuf.roots["default"] = {});

export const start_scan_request = $root.start_scan_request = (() => {

    /**
     * Properties of a start_scan_request.
     * @typedef {Object} start_scan_request.$Properties
     * @property {string|null} [path] start_scan_request path
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a start_scan_request.
     * @exports Istart_scan_request
     * @interface Istart_scan_request
     * @augments start_scan_request.$Properties
     * @deprecated Use start_scan_request.$Properties instead.
     */

    /**
     * Shape of a start_scan_request.
     * @typedef {start_scan_request.$Properties} start_scan_request.$Shape
     */

    /**
     * Constructs a new start_scan_request.
     * @exports start_scan_request
     * @classdesc Represents a start_scan_request.
     * @constructor
     * @param {start_scan_request.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const start_scan_request = function (properties) {
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * start_scan_request path.
     * @member {string} path
     * @memberof start_scan_request
     * @instance
     */
    start_scan_request.prototype.path = "";

    /**
     * Creates a new start_scan_request instance using the specified properties.
     * @function create
     * @memberof start_scan_request
     * @static
     * @param {start_scan_request.$Properties=} [properties] Properties to set
     * @returns {start_scan_request} start_scan_request instance
     * @type {{
     *   (properties: start_scan_request.$Shape): start_scan_request & start_scan_request.$Shape;
     *   (properties?: start_scan_request.$Properties): start_scan_request;
     * }}
     */
    start_scan_request.create = function(properties) {
        return new start_scan_request(properties);
    };

    /**
     * Encodes the specified start_scan_request message. Does not implicitly {@link start_scan_request.verify|verify} messages.
     * @function encode
     * @memberof start_scan_request
     * @static
     * @param {start_scan_request.$Properties} message start_scan_request message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    start_scan_request.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.path != null && $Object.hasOwnProperty.call(message, "path") && message.path !== "")
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.path);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified start_scan_request message, length delimited. Does not implicitly {@link start_scan_request.verify|verify} messages.
     * @function encodeDelimited
     * @memberof start_scan_request
     * @static
     * @param {start_scan_request.$Properties} message start_scan_request message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    start_scan_request.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a start_scan_request message from the specified reader or buffer.
     * @function decode
     * @memberof start_scan_request
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {start_scan_request & start_scan_request.$Shape} start_scan_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    start_scan_request.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end = length === $undefined ? reader.len : reader.pos + length, message = _target || new $root.start_scan_request(), value;
        while (reader.pos < end) {
            let start = reader.pos;
            let tag = reader.tag();
            if (tag === _end) {
                _end = $undefined;
                break;
            }
            let wireType = tag & 7;
            switch (tag >>>= 3) {
            case 1: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.path = value;
                    else
                        delete message.path;
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a start_scan_request message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof start_scan_request
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {start_scan_request & start_scan_request.$Shape} start_scan_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    start_scan_request.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a start_scan_request message.
     * @function verify
     * @memberof start_scan_request
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    start_scan_request.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.path != null && $Object.hasOwnProperty.call(message, "path"))
            if (!$util.isString(message.path))
                return "path: string expected";
        return null;
    };

    /**
     * Creates a start_scan_request message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof start_scan_request
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {start_scan_request} start_scan_request
     */
    start_scan_request.fromObject = function (object, _depth) {
        if (object instanceof $root.start_scan_request)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".start_scan_request: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.start_scan_request();
        if (object.path != null)
            if (typeof object.path !== "string" || object.path.length)
                message.path = $String(object.path);
        return message;
    };

    /**
     * Creates a plain object from a start_scan_request message. Also converts values to other types if specified.
     * @function toObject
     * @memberof start_scan_request
     * @static
     * @param {start_scan_request} message start_scan_request
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    start_scan_request.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.defaults)
            object.path = "";
        if (message.path != null && $Object.hasOwnProperty.call(message, "path"))
            object.path = message.path;
        return object;
    };

    /**
     * Converts this start_scan_request to JSON.
     * @function toJSON
     * @memberof start_scan_request
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    start_scan_request.prototype.toJSON = function() {
        return start_scan_request.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for start_scan_request
     * @function getTypeUrl
     * @memberof start_scan_request
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    start_scan_request.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/start_scan_request";
    };

    return start_scan_request;
})();

export const scan_ack = $root.scan_ack = (() => {

    /**
     * Properties of a scan_ack.
     * @typedef {Object} scan_ack.$Properties
     * @property {boolean|null} [ok] scan_ack ok
     * @property {string|null} [error] scan_ack error
     * @property {number|null} [rootNodeId] scan_ack rootNodeId
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a scan_ack.
     * @exports Iscan_ack
     * @interface Iscan_ack
     * @augments scan_ack.$Properties
     * @deprecated Use scan_ack.$Properties instead.
     */

    /**
     * Shape of a scan_ack.
     * @typedef {scan_ack.$Properties} scan_ack.$Shape
     */

    /**
     * Constructs a new scan_ack.
     * @exports scan_ack
     * @classdesc Represents a scan_ack.
     * @constructor
     * @param {scan_ack.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const scan_ack = function (properties) {
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * scan_ack ok.
     * @member {boolean} ok
     * @memberof scan_ack
     * @instance
     */
    scan_ack.prototype.ok = false;

    /**
     * scan_ack error.
     * @member {string} error
     * @memberof scan_ack
     * @instance
     */
    scan_ack.prototype.error = "";

    /**
     * scan_ack rootNodeId.
     * @member {number} rootNodeId
     * @memberof scan_ack
     * @instance
     */
    scan_ack.prototype.rootNodeId = 0;

    /**
     * Creates a new scan_ack instance using the specified properties.
     * @function create
     * @memberof scan_ack
     * @static
     * @param {scan_ack.$Properties=} [properties] Properties to set
     * @returns {scan_ack} scan_ack instance
     * @type {{
     *   (properties: scan_ack.$Shape): scan_ack & scan_ack.$Shape;
     *   (properties?: scan_ack.$Properties): scan_ack;
     * }}
     */
    scan_ack.create = function(properties) {
        return new scan_ack(properties);
    };

    /**
     * Encodes the specified scan_ack message. Does not implicitly {@link scan_ack.verify|verify} messages.
     * @function encode
     * @memberof scan_ack
     * @static
     * @param {scan_ack.$Properties} message scan_ack message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    scan_ack.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.ok != null && $Object.hasOwnProperty.call(message, "ok") && message.ok !== false)
            writer.uint32(/* id 1, wireType 0 =*/8).bool(message.ok);
        if (message.error != null && $Object.hasOwnProperty.call(message, "error") && message.error !== "")
            writer.uint32(/* id 2, wireType 2 =*/18).string(message.error);
        if (message.rootNodeId != null && $Object.hasOwnProperty.call(message, "rootNodeId") && message.rootNodeId !== 0)
            writer.uint32(/* id 3, wireType 0 =*/24).uint32(message.rootNodeId);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified scan_ack message, length delimited. Does not implicitly {@link scan_ack.verify|verify} messages.
     * @function encodeDelimited
     * @memberof scan_ack
     * @static
     * @param {scan_ack.$Properties} message scan_ack message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    scan_ack.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a scan_ack message from the specified reader or buffer.
     * @function decode
     * @memberof scan_ack
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {scan_ack & scan_ack.$Shape} scan_ack
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    scan_ack.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end = length === $undefined ? reader.len : reader.pos + length, message = _target || new $root.scan_ack(), value;
        while (reader.pos < end) {
            let start = reader.pos;
            let tag = reader.tag();
            if (tag === _end) {
                _end = $undefined;
                break;
            }
            let wireType = tag & 7;
            switch (tag >>>= 3) {
            case 1: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.bool())
                        message.ok = value;
                    else
                        delete message.ok;
                    continue;
                }
            case 2: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.error = value;
                    else
                        delete message.error;
                    continue;
                }
            case 3: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.uint32())
                        message.rootNodeId = value;
                    else
                        delete message.rootNodeId;
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a scan_ack message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof scan_ack
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {scan_ack & scan_ack.$Shape} scan_ack
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    scan_ack.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a scan_ack message.
     * @function verify
     * @memberof scan_ack
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    scan_ack.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.ok != null && $Object.hasOwnProperty.call(message, "ok"))
            if (typeof message.ok !== "boolean")
                return "ok: boolean expected";
        if (message.error != null && $Object.hasOwnProperty.call(message, "error"))
            if (!$util.isString(message.error))
                return "error: string expected";
        if (message.rootNodeId != null && $Object.hasOwnProperty.call(message, "rootNodeId"))
            if (!$util.isInteger(message.rootNodeId))
                return "rootNodeId: integer expected";
        return null;
    };

    /**
     * Creates a scan_ack message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof scan_ack
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {scan_ack} scan_ack
     */
    scan_ack.fromObject = function (object, _depth) {
        if (object instanceof $root.scan_ack)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".scan_ack: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.scan_ack();
        if (object.ok != null)
            if (object.ok)
                message.ok = $Boolean(object.ok);
        if (object.error != null)
            if (typeof object.error !== "string" || object.error.length)
                message.error = $String(object.error);
        if (object.rootNodeId != null)
            if ($Number(object.rootNodeId) !== 0)
                message.rootNodeId = object.rootNodeId >>> 0;
        return message;
    };

    /**
     * Creates a plain object from a scan_ack message. Also converts values to other types if specified.
     * @function toObject
     * @memberof scan_ack
     * @static
     * @param {scan_ack} message scan_ack
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    scan_ack.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.defaults) {
            object.ok = false;
            object.error = "";
            object.rootNodeId = 0;
        }
        if (message.ok != null && $Object.hasOwnProperty.call(message, "ok"))
            object.ok = message.ok;
        if (message.error != null && $Object.hasOwnProperty.call(message, "error"))
            object.error = message.error;
        if (message.rootNodeId != null && $Object.hasOwnProperty.call(message, "rootNodeId"))
            object.rootNodeId = message.rootNodeId;
        return object;
    };

    /**
     * Converts this scan_ack to JSON.
     * @function toJSON
     * @memberof scan_ack
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    scan_ack.prototype.toJSON = function() {
        return scan_ack.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for scan_ack
     * @function getTypeUrl
     * @memberof scan_ack
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    scan_ack.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/scan_ack";
    };

    return scan_ack;
})();

export const scan_progress = $root.scan_progress = (() => {

    /**
     * Properties of a scan_progress.
     * @typedef {Object} scan_progress.$Properties
     * @property {boolean|null} [done] scan_progress done
     * @property {number|null} [filesScanned] scan_progress filesScanned
     * @property {number|null} [dirsScanned] scan_progress dirsScanned
     * @property {number|Long|null} [bytesScanned] scan_progress bytesScanned
     * @property {string|null} [currentPath] scan_progress currentPath
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a scan_progress.
     * @exports Iscan_progress
     * @interface Iscan_progress
     * @augments scan_progress.$Properties
     * @deprecated Use scan_progress.$Properties instead.
     */

    /**
     * Shape of a scan_progress.
     * @typedef {scan_progress.$Properties} scan_progress.$Shape
     */

    /**
     * Constructs a new scan_progress.
     * @exports scan_progress
     * @classdesc Represents a scan_progress.
     * @constructor
     * @param {scan_progress.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const scan_progress = function (properties) {
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * scan_progress done.
     * @member {boolean} done
     * @memberof scan_progress
     * @instance
     */
    scan_progress.prototype.done = false;

    /**
     * scan_progress filesScanned.
     * @member {number} filesScanned
     * @memberof scan_progress
     * @instance
     */
    scan_progress.prototype.filesScanned = 0;

    /**
     * scan_progress dirsScanned.
     * @member {number} dirsScanned
     * @memberof scan_progress
     * @instance
     */
    scan_progress.prototype.dirsScanned = 0;

    /**
     * scan_progress bytesScanned.
     * @member {number|Long} bytesScanned
     * @memberof scan_progress
     * @instance
     */
    scan_progress.prototype.bytesScanned = $util.Long ? $util.Long.fromBits(0,0,true) : 0;

    /**
     * scan_progress currentPath.
     * @member {string} currentPath
     * @memberof scan_progress
     * @instance
     */
    scan_progress.prototype.currentPath = "";

    /**
     * Creates a new scan_progress instance using the specified properties.
     * @function create
     * @memberof scan_progress
     * @static
     * @param {scan_progress.$Properties=} [properties] Properties to set
     * @returns {scan_progress} scan_progress instance
     * @type {{
     *   (properties: scan_progress.$Shape): scan_progress & scan_progress.$Shape;
     *   (properties?: scan_progress.$Properties): scan_progress;
     * }}
     */
    scan_progress.create = function(properties) {
        return new scan_progress(properties);
    };

    /**
     * Encodes the specified scan_progress message. Does not implicitly {@link scan_progress.verify|verify} messages.
     * @function encode
     * @memberof scan_progress
     * @static
     * @param {scan_progress.$Properties} message scan_progress message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    scan_progress.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.done != null && $Object.hasOwnProperty.call(message, "done") && message.done !== false)
            writer.uint32(/* id 1, wireType 0 =*/8).bool(message.done);
        if (message.filesScanned != null && $Object.hasOwnProperty.call(message, "filesScanned") && message.filesScanned !== 0)
            writer.uint32(/* id 2, wireType 0 =*/16).uint32(message.filesScanned);
        if (message.dirsScanned != null && $Object.hasOwnProperty.call(message, "dirsScanned") && message.dirsScanned !== 0)
            writer.uint32(/* id 3, wireType 0 =*/24).uint32(message.dirsScanned);
        if (message.bytesScanned != null && $Object.hasOwnProperty.call(message, "bytesScanned") && (typeof message.bytesScanned === "object" ? message.bytesScanned.low || message.bytesScanned.high : message.bytesScanned !== 0))
            writer.uint32(/* id 4, wireType 0 =*/32).uint64(message.bytesScanned);
        if (message.currentPath != null && $Object.hasOwnProperty.call(message, "currentPath") && message.currentPath !== "")
            writer.uint32(/* id 5, wireType 2 =*/42).string(message.currentPath);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified scan_progress message, length delimited. Does not implicitly {@link scan_progress.verify|verify} messages.
     * @function encodeDelimited
     * @memberof scan_progress
     * @static
     * @param {scan_progress.$Properties} message scan_progress message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    scan_progress.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a scan_progress message from the specified reader or buffer.
     * @function decode
     * @memberof scan_progress
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {scan_progress & scan_progress.$Shape} scan_progress
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    scan_progress.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end = length === $undefined ? reader.len : reader.pos + length, message = _target || new $root.scan_progress(), value;
        while (reader.pos < end) {
            let start = reader.pos;
            let tag = reader.tag();
            if (tag === _end) {
                _end = $undefined;
                break;
            }
            let wireType = tag & 7;
            switch (tag >>>= 3) {
            case 1: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.bool())
                        message.done = value;
                    else
                        delete message.done;
                    continue;
                }
            case 2: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.uint32())
                        message.filesScanned = value;
                    else
                        delete message.filesScanned;
                    continue;
                }
            case 3: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.uint32())
                        message.dirsScanned = value;
                    else
                        delete message.dirsScanned;
                    continue;
                }
            case 4: {
                    if (wireType !== 0)
                        break;
                    if (typeof (value = reader.uint64()) === "object" ? value.low || value.high : value !== 0)
                        message.bytesScanned = value;
                    else
                        delete message.bytesScanned;
                    continue;
                }
            case 5: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.currentPath = value;
                    else
                        delete message.currentPath;
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a scan_progress message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof scan_progress
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {scan_progress & scan_progress.$Shape} scan_progress
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    scan_progress.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a scan_progress message.
     * @function verify
     * @memberof scan_progress
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    scan_progress.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.done != null && $Object.hasOwnProperty.call(message, "done"))
            if (typeof message.done !== "boolean")
                return "done: boolean expected";
        if (message.filesScanned != null && $Object.hasOwnProperty.call(message, "filesScanned"))
            if (!$util.isInteger(message.filesScanned))
                return "filesScanned: integer expected";
        if (message.dirsScanned != null && $Object.hasOwnProperty.call(message, "dirsScanned"))
            if (!$util.isInteger(message.dirsScanned))
                return "dirsScanned: integer expected";
        if (message.bytesScanned != null && $Object.hasOwnProperty.call(message, "bytesScanned"))
            if (!$util.isInteger(message.bytesScanned) && !(message.bytesScanned && $util.isInteger(message.bytesScanned.low) && $util.isInteger(message.bytesScanned.high)))
                return "bytesScanned: integer|Long expected";
        if (message.currentPath != null && $Object.hasOwnProperty.call(message, "currentPath"))
            if (!$util.isString(message.currentPath))
                return "currentPath: string expected";
        return null;
    };

    /**
     * Creates a scan_progress message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof scan_progress
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {scan_progress} scan_progress
     */
    scan_progress.fromObject = function (object, _depth) {
        if (object instanceof $root.scan_progress)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".scan_progress: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.scan_progress();
        if (object.done != null)
            if (object.done)
                message.done = $Boolean(object.done);
        if (object.filesScanned != null)
            if ($Number(object.filesScanned) !== 0)
                message.filesScanned = object.filesScanned >>> 0;
        if (object.dirsScanned != null)
            if ($Number(object.dirsScanned) !== 0)
                message.dirsScanned = object.dirsScanned >>> 0;
        if (object.bytesScanned != null)
            if (typeof object.bytesScanned === "object" ? object.bytesScanned.low || object.bytesScanned.high : $Number(object.bytesScanned) !== 0)
                if ($util.Long)
                    message.bytesScanned = $util.Long.fromValue(object.bytesScanned, true);
                else if (typeof object.bytesScanned === "string")
                    message.bytesScanned = $parseInt(object.bytesScanned, 10);
                else if (typeof object.bytesScanned === "number")
                    message.bytesScanned = object.bytesScanned;
                else if (typeof object.bytesScanned === "object")
                    message.bytesScanned = new $util.LongBits(object.bytesScanned.low >>> 0, object.bytesScanned.high >>> 0).toNumber(true);
        if (object.currentPath != null)
            if (typeof object.currentPath !== "string" || object.currentPath.length)
                message.currentPath = $String(object.currentPath);
        return message;
    };

    /**
     * Creates a plain object from a scan_progress message. Also converts values to other types if specified.
     * @function toObject
     * @memberof scan_progress
     * @static
     * @param {scan_progress} message scan_progress
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    scan_progress.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.defaults) {
            object.done = false;
            object.filesScanned = 0;
            object.dirsScanned = 0;
            if ($util.Long) {
                let long = new $util.Long(0, 0, true);
                object.bytesScanned = options.longs === $String ? long.toString() : options.longs === $Number ? long.toNumber() : typeof $BigInt !== "undefined" && options.longs === $BigInt ? long.toBigInt() : long;
            } else
                object.bytesScanned = options.longs === $String ? "0" : typeof $BigInt !== "undefined" && options.longs === $BigInt ? $BigInt("0") : 0;
            object.currentPath = "";
        }
        if (message.done != null && $Object.hasOwnProperty.call(message, "done"))
            object.done = message.done;
        if (message.filesScanned != null && $Object.hasOwnProperty.call(message, "filesScanned"))
            object.filesScanned = message.filesScanned;
        if (message.dirsScanned != null && $Object.hasOwnProperty.call(message, "dirsScanned"))
            object.dirsScanned = message.dirsScanned;
        if (message.bytesScanned != null && $Object.hasOwnProperty.call(message, "bytesScanned"))
            if (typeof $BigInt !== "undefined" && options.longs === $BigInt)
                object.bytesScanned = typeof message.bytesScanned === "number" ? $BigInt(message.bytesScanned) : $util.Long.fromBits(message.bytesScanned.low >>> 0, message.bytesScanned.high >>> 0, true).toBigInt();
            else if (typeof message.bytesScanned === "number")
                object.bytesScanned = options.longs === $String ? $String(message.bytesScanned) : message.bytesScanned;
            else
                object.bytesScanned = options.longs === $String ? $util.Long.prototype.toString.call(message.bytesScanned) : options.longs === $Number ? new $util.LongBits(message.bytesScanned.low >>> 0, message.bytesScanned.high >>> 0).toNumber(true) : message.bytesScanned;
        if (message.currentPath != null && $Object.hasOwnProperty.call(message, "currentPath"))
            object.currentPath = message.currentPath;
        return object;
    };

    /**
     * Converts this scan_progress to JSON.
     * @function toJSON
     * @memberof scan_progress
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    scan_progress.prototype.toJSON = function() {
        return scan_progress.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for scan_progress
     * @function getTypeUrl
     * @memberof scan_progress
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    scan_progress.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/scan_progress";
    };

    return scan_progress;
})();

export const get_tree_node_request = $root.get_tree_node_request = (() => {

    /**
     * Properties of a get_tree_node_request.
     * @typedef {Object} get_tree_node_request.$Properties
     * @property {number|null} [nodeId] get_tree_node_request nodeId
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a get_tree_node_request.
     * @exports Iget_tree_node_request
     * @interface Iget_tree_node_request
     * @augments get_tree_node_request.$Properties
     * @deprecated Use get_tree_node_request.$Properties instead.
     */

    /**
     * Shape of a get_tree_node_request.
     * @typedef {get_tree_node_request.$Properties} get_tree_node_request.$Shape
     */

    /**
     * Constructs a new get_tree_node_request.
     * @exports get_tree_node_request
     * @classdesc Represents a get_tree_node_request.
     * @constructor
     * @param {get_tree_node_request.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const get_tree_node_request = function (properties) {
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * get_tree_node_request nodeId.
     * @member {number} nodeId
     * @memberof get_tree_node_request
     * @instance
     */
    get_tree_node_request.prototype.nodeId = 0;

    /**
     * Creates a new get_tree_node_request instance using the specified properties.
     * @function create
     * @memberof get_tree_node_request
     * @static
     * @param {get_tree_node_request.$Properties=} [properties] Properties to set
     * @returns {get_tree_node_request} get_tree_node_request instance
     * @type {{
     *   (properties: get_tree_node_request.$Shape): get_tree_node_request & get_tree_node_request.$Shape;
     *   (properties?: get_tree_node_request.$Properties): get_tree_node_request;
     * }}
     */
    get_tree_node_request.create = function(properties) {
        return new get_tree_node_request(properties);
    };

    /**
     * Encodes the specified get_tree_node_request message. Does not implicitly {@link get_tree_node_request.verify|verify} messages.
     * @function encode
     * @memberof get_tree_node_request
     * @static
     * @param {get_tree_node_request.$Properties} message get_tree_node_request message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    get_tree_node_request.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.nodeId != null && $Object.hasOwnProperty.call(message, "nodeId") && message.nodeId !== 0)
            writer.uint32(/* id 1, wireType 0 =*/8).uint32(message.nodeId);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified get_tree_node_request message, length delimited. Does not implicitly {@link get_tree_node_request.verify|verify} messages.
     * @function encodeDelimited
     * @memberof get_tree_node_request
     * @static
     * @param {get_tree_node_request.$Properties} message get_tree_node_request message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    get_tree_node_request.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a get_tree_node_request message from the specified reader or buffer.
     * @function decode
     * @memberof get_tree_node_request
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {get_tree_node_request & get_tree_node_request.$Shape} get_tree_node_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    get_tree_node_request.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end = length === $undefined ? reader.len : reader.pos + length, message = _target || new $root.get_tree_node_request(), value;
        while (reader.pos < end) {
            let start = reader.pos;
            let tag = reader.tag();
            if (tag === _end) {
                _end = $undefined;
                break;
            }
            let wireType = tag & 7;
            switch (tag >>>= 3) {
            case 1: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.uint32())
                        message.nodeId = value;
                    else
                        delete message.nodeId;
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a get_tree_node_request message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof get_tree_node_request
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {get_tree_node_request & get_tree_node_request.$Shape} get_tree_node_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    get_tree_node_request.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a get_tree_node_request message.
     * @function verify
     * @memberof get_tree_node_request
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    get_tree_node_request.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.nodeId != null && $Object.hasOwnProperty.call(message, "nodeId"))
            if (!$util.isInteger(message.nodeId))
                return "nodeId: integer expected";
        return null;
    };

    /**
     * Creates a get_tree_node_request message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof get_tree_node_request
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {get_tree_node_request} get_tree_node_request
     */
    get_tree_node_request.fromObject = function (object, _depth) {
        if (object instanceof $root.get_tree_node_request)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".get_tree_node_request: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.get_tree_node_request();
        if (object.nodeId != null)
            if ($Number(object.nodeId) !== 0)
                message.nodeId = object.nodeId >>> 0;
        return message;
    };

    /**
     * Creates a plain object from a get_tree_node_request message. Also converts values to other types if specified.
     * @function toObject
     * @memberof get_tree_node_request
     * @static
     * @param {get_tree_node_request} message get_tree_node_request
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    get_tree_node_request.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.defaults)
            object.nodeId = 0;
        if (message.nodeId != null && $Object.hasOwnProperty.call(message, "nodeId"))
            object.nodeId = message.nodeId;
        return object;
    };

    /**
     * Converts this get_tree_node_request to JSON.
     * @function toJSON
     * @memberof get_tree_node_request
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    get_tree_node_request.prototype.toJSON = function() {
        return get_tree_node_request.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for get_tree_node_request
     * @function getTypeUrl
     * @memberof get_tree_node_request
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    get_tree_node_request.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/get_tree_node_request";
    };

    return get_tree_node_request;
})();

export const tree_node_child = $root.tree_node_child = (() => {

    /**
     * Properties of a tree_node_child.
     * @typedef {Object} tree_node_child.$Properties
     * @property {number|null} [nodeId] tree_node_child nodeId
     * @property {string|null} [name] tree_node_child name
     * @property {number|Long|null} [size] tree_node_child size
     * @property {boolean|null} [isDir] tree_node_child isDir
     * @property {boolean|null} [isSymlink] tree_node_child isSymlink
     * @property {boolean|null} [complete] tree_node_child complete
     * @property {boolean|null} [isAggregate] tree_node_child isAggregate
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a tree_node_child.
     * @exports Itree_node_child
     * @interface Itree_node_child
     * @augments tree_node_child.$Properties
     * @deprecated Use tree_node_child.$Properties instead.
     */

    /**
     * Shape of a tree_node_child.
     * @typedef {tree_node_child.$Properties} tree_node_child.$Shape
     */

    /**
     * Constructs a new tree_node_child.
     * @exports tree_node_child
     * @classdesc Represents a tree_node_child.
     * @constructor
     * @param {tree_node_child.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const tree_node_child = function (properties) {
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * tree_node_child nodeId.
     * @member {number} nodeId
     * @memberof tree_node_child
     * @instance
     */
    tree_node_child.prototype.nodeId = 0;

    /**
     * tree_node_child name.
     * @member {string} name
     * @memberof tree_node_child
     * @instance
     */
    tree_node_child.prototype.name = "";

    /**
     * tree_node_child size.
     * @member {number|Long} size
     * @memberof tree_node_child
     * @instance
     */
    tree_node_child.prototype.size = $util.Long ? $util.Long.fromBits(0,0,true) : 0;

    /**
     * tree_node_child isDir.
     * @member {boolean} isDir
     * @memberof tree_node_child
     * @instance
     */
    tree_node_child.prototype.isDir = false;

    /**
     * tree_node_child isSymlink.
     * @member {boolean} isSymlink
     * @memberof tree_node_child
     * @instance
     */
    tree_node_child.prototype.isSymlink = false;

    /**
     * tree_node_child complete.
     * @member {boolean} complete
     * @memberof tree_node_child
     * @instance
     */
    tree_node_child.prototype.complete = false;

    /**
     * tree_node_child isAggregate.
     * @member {boolean} isAggregate
     * @memberof tree_node_child
     * @instance
     */
    tree_node_child.prototype.isAggregate = false;

    /**
     * Creates a new tree_node_child instance using the specified properties.
     * @function create
     * @memberof tree_node_child
     * @static
     * @param {tree_node_child.$Properties=} [properties] Properties to set
     * @returns {tree_node_child} tree_node_child instance
     * @type {{
     *   (properties: tree_node_child.$Shape): tree_node_child & tree_node_child.$Shape;
     *   (properties?: tree_node_child.$Properties): tree_node_child;
     * }}
     */
    tree_node_child.create = function(properties) {
        return new tree_node_child(properties);
    };

    /**
     * Encodes the specified tree_node_child message. Does not implicitly {@link tree_node_child.verify|verify} messages.
     * @function encode
     * @memberof tree_node_child
     * @static
     * @param {tree_node_child.$Properties} message tree_node_child message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    tree_node_child.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.nodeId != null && $Object.hasOwnProperty.call(message, "nodeId") && message.nodeId !== 0)
            writer.uint32(/* id 1, wireType 0 =*/8).uint32(message.nodeId);
        if (message.name != null && $Object.hasOwnProperty.call(message, "name") && message.name !== "")
            writer.uint32(/* id 2, wireType 2 =*/18).string(message.name);
        if (message.size != null && $Object.hasOwnProperty.call(message, "size") && (typeof message.size === "object" ? message.size.low || message.size.high : message.size !== 0))
            writer.uint32(/* id 3, wireType 0 =*/24).uint64(message.size);
        if (message.isDir != null && $Object.hasOwnProperty.call(message, "isDir") && message.isDir !== false)
            writer.uint32(/* id 4, wireType 0 =*/32).bool(message.isDir);
        if (message.isSymlink != null && $Object.hasOwnProperty.call(message, "isSymlink") && message.isSymlink !== false)
            writer.uint32(/* id 5, wireType 0 =*/40).bool(message.isSymlink);
        if (message.complete != null && $Object.hasOwnProperty.call(message, "complete") && message.complete !== false)
            writer.uint32(/* id 6, wireType 0 =*/48).bool(message.complete);
        if (message.isAggregate != null && $Object.hasOwnProperty.call(message, "isAggregate") && message.isAggregate !== false)
            writer.uint32(/* id 7, wireType 0 =*/56).bool(message.isAggregate);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified tree_node_child message, length delimited. Does not implicitly {@link tree_node_child.verify|verify} messages.
     * @function encodeDelimited
     * @memberof tree_node_child
     * @static
     * @param {tree_node_child.$Properties} message tree_node_child message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    tree_node_child.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a tree_node_child message from the specified reader or buffer.
     * @function decode
     * @memberof tree_node_child
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {tree_node_child & tree_node_child.$Shape} tree_node_child
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    tree_node_child.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end = length === $undefined ? reader.len : reader.pos + length, message = _target || new $root.tree_node_child(), value;
        while (reader.pos < end) {
            let start = reader.pos;
            let tag = reader.tag();
            if (tag === _end) {
                _end = $undefined;
                break;
            }
            let wireType = tag & 7;
            switch (tag >>>= 3) {
            case 1: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.uint32())
                        message.nodeId = value;
                    else
                        delete message.nodeId;
                    continue;
                }
            case 2: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.name = value;
                    else
                        delete message.name;
                    continue;
                }
            case 3: {
                    if (wireType !== 0)
                        break;
                    if (typeof (value = reader.uint64()) === "object" ? value.low || value.high : value !== 0)
                        message.size = value;
                    else
                        delete message.size;
                    continue;
                }
            case 4: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.bool())
                        message.isDir = value;
                    else
                        delete message.isDir;
                    continue;
                }
            case 5: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.bool())
                        message.isSymlink = value;
                    else
                        delete message.isSymlink;
                    continue;
                }
            case 6: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.bool())
                        message.complete = value;
                    else
                        delete message.complete;
                    continue;
                }
            case 7: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.bool())
                        message.isAggregate = value;
                    else
                        delete message.isAggregate;
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a tree_node_child message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof tree_node_child
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {tree_node_child & tree_node_child.$Shape} tree_node_child
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    tree_node_child.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a tree_node_child message.
     * @function verify
     * @memberof tree_node_child
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    tree_node_child.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.nodeId != null && $Object.hasOwnProperty.call(message, "nodeId"))
            if (!$util.isInteger(message.nodeId))
                return "nodeId: integer expected";
        if (message.name != null && $Object.hasOwnProperty.call(message, "name"))
            if (!$util.isString(message.name))
                return "name: string expected";
        if (message.size != null && $Object.hasOwnProperty.call(message, "size"))
            if (!$util.isInteger(message.size) && !(message.size && $util.isInteger(message.size.low) && $util.isInteger(message.size.high)))
                return "size: integer|Long expected";
        if (message.isDir != null && $Object.hasOwnProperty.call(message, "isDir"))
            if (typeof message.isDir !== "boolean")
                return "isDir: boolean expected";
        if (message.isSymlink != null && $Object.hasOwnProperty.call(message, "isSymlink"))
            if (typeof message.isSymlink !== "boolean")
                return "isSymlink: boolean expected";
        if (message.complete != null && $Object.hasOwnProperty.call(message, "complete"))
            if (typeof message.complete !== "boolean")
                return "complete: boolean expected";
        if (message.isAggregate != null && $Object.hasOwnProperty.call(message, "isAggregate"))
            if (typeof message.isAggregate !== "boolean")
                return "isAggregate: boolean expected";
        return null;
    };

    /**
     * Creates a tree_node_child message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof tree_node_child
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {tree_node_child} tree_node_child
     */
    tree_node_child.fromObject = function (object, _depth) {
        if (object instanceof $root.tree_node_child)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".tree_node_child: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.tree_node_child();
        if (object.nodeId != null)
            if ($Number(object.nodeId) !== 0)
                message.nodeId = object.nodeId >>> 0;
        if (object.name != null)
            if (typeof object.name !== "string" || object.name.length)
                message.name = $String(object.name);
        if (object.size != null)
            if (typeof object.size === "object" ? object.size.low || object.size.high : $Number(object.size) !== 0)
                if ($util.Long)
                    message.size = $util.Long.fromValue(object.size, true);
                else if (typeof object.size === "string")
                    message.size = $parseInt(object.size, 10);
                else if (typeof object.size === "number")
                    message.size = object.size;
                else if (typeof object.size === "object")
                    message.size = new $util.LongBits(object.size.low >>> 0, object.size.high >>> 0).toNumber(true);
        if (object.isDir != null)
            if (object.isDir)
                message.isDir = $Boolean(object.isDir);
        if (object.isSymlink != null)
            if (object.isSymlink)
                message.isSymlink = $Boolean(object.isSymlink);
        if (object.complete != null)
            if (object.complete)
                message.complete = $Boolean(object.complete);
        if (object.isAggregate != null)
            if (object.isAggregate)
                message.isAggregate = $Boolean(object.isAggregate);
        return message;
    };

    /**
     * Creates a plain object from a tree_node_child message. Also converts values to other types if specified.
     * @function toObject
     * @memberof tree_node_child
     * @static
     * @param {tree_node_child} message tree_node_child
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    tree_node_child.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.defaults) {
            object.nodeId = 0;
            object.name = "";
            if ($util.Long) {
                let long = new $util.Long(0, 0, true);
                object.size = options.longs === $String ? long.toString() : options.longs === $Number ? long.toNumber() : typeof $BigInt !== "undefined" && options.longs === $BigInt ? long.toBigInt() : long;
            } else
                object.size = options.longs === $String ? "0" : typeof $BigInt !== "undefined" && options.longs === $BigInt ? $BigInt("0") : 0;
            object.isDir = false;
            object.isSymlink = false;
            object.complete = false;
            object.isAggregate = false;
        }
        if (message.nodeId != null && $Object.hasOwnProperty.call(message, "nodeId"))
            object.nodeId = message.nodeId;
        if (message.name != null && $Object.hasOwnProperty.call(message, "name"))
            object.name = message.name;
        if (message.size != null && $Object.hasOwnProperty.call(message, "size"))
            if (typeof $BigInt !== "undefined" && options.longs === $BigInt)
                object.size = typeof message.size === "number" ? $BigInt(message.size) : $util.Long.fromBits(message.size.low >>> 0, message.size.high >>> 0, true).toBigInt();
            else if (typeof message.size === "number")
                object.size = options.longs === $String ? $String(message.size) : message.size;
            else
                object.size = options.longs === $String ? $util.Long.prototype.toString.call(message.size) : options.longs === $Number ? new $util.LongBits(message.size.low >>> 0, message.size.high >>> 0).toNumber(true) : message.size;
        if (message.isDir != null && $Object.hasOwnProperty.call(message, "isDir"))
            object.isDir = message.isDir;
        if (message.isSymlink != null && $Object.hasOwnProperty.call(message, "isSymlink"))
            object.isSymlink = message.isSymlink;
        if (message.complete != null && $Object.hasOwnProperty.call(message, "complete"))
            object.complete = message.complete;
        if (message.isAggregate != null && $Object.hasOwnProperty.call(message, "isAggregate"))
            object.isAggregate = message.isAggregate;
        return object;
    };

    /**
     * Converts this tree_node_child to JSON.
     * @function toJSON
     * @memberof tree_node_child
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    tree_node_child.prototype.toJSON = function() {
        return tree_node_child.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for tree_node_child
     * @function getTypeUrl
     * @memberof tree_node_child
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    tree_node_child.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/tree_node_child";
    };

    return tree_node_child;
})();

export const tree_node_children = $root.tree_node_children = (() => {

    /**
     * Properties of a tree_node_children.
     * @typedef {Object} tree_node_children.$Properties
     * @property {boolean|null} [ok] tree_node_children ok
     * @property {string|null} [error] tree_node_children error
     * @property {Array.<tree_node_child.$Properties>|null} [children] tree_node_children children
     * @property {number|null} [totalChildCount] tree_node_children totalChildCount
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a tree_node_children.
     * @exports Itree_node_children
     * @interface Itree_node_children
     * @augments tree_node_children.$Properties
     * @deprecated Use tree_node_children.$Properties instead.
     */

    /**
     * Shape of a tree_node_children.
     * @typedef {tree_node_children.$Properties} tree_node_children.$Shape
     */

    /**
     * Constructs a new tree_node_children.
     * @exports tree_node_children
     * @classdesc Represents a tree_node_children.
     * @constructor
     * @param {tree_node_children.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const tree_node_children = function (properties) {
        this.children = [];
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * tree_node_children ok.
     * @member {boolean} ok
     * @memberof tree_node_children
     * @instance
     */
    tree_node_children.prototype.ok = false;

    /**
     * tree_node_children error.
     * @member {string} error
     * @memberof tree_node_children
     * @instance
     */
    tree_node_children.prototype.error = "";

    /**
     * tree_node_children children.
     * @member {Array.<tree_node_child.$Properties>} children
     * @memberof tree_node_children
     * @instance
     */
    tree_node_children.prototype.children = $util.emptyArray;

    /**
     * tree_node_children totalChildCount.
     * @member {number} totalChildCount
     * @memberof tree_node_children
     * @instance
     */
    tree_node_children.prototype.totalChildCount = 0;

    /**
     * Creates a new tree_node_children instance using the specified properties.
     * @function create
     * @memberof tree_node_children
     * @static
     * @param {tree_node_children.$Properties=} [properties] Properties to set
     * @returns {tree_node_children} tree_node_children instance
     * @type {{
     *   (properties: tree_node_children.$Shape): tree_node_children & tree_node_children.$Shape;
     *   (properties?: tree_node_children.$Properties): tree_node_children;
     * }}
     */
    tree_node_children.create = function(properties) {
        return new tree_node_children(properties);
    };

    /**
     * Encodes the specified tree_node_children message. Does not implicitly {@link tree_node_children.verify|verify} messages.
     * @function encode
     * @memberof tree_node_children
     * @static
     * @param {tree_node_children.$Properties} message tree_node_children message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    tree_node_children.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.ok != null && $Object.hasOwnProperty.call(message, "ok") && message.ok !== false)
            writer.uint32(/* id 1, wireType 0 =*/8).bool(message.ok);
        if (message.error != null && $Object.hasOwnProperty.call(message, "error") && message.error !== "")
            writer.uint32(/* id 2, wireType 2 =*/18).string(message.error);
        if (message.children != null && message.children.length)
            for (let i = 0; i < message.children.length; ++i)
                $root.tree_node_child.encode(message.children[i], writer.uint32(/* id 3, wireType 2 =*/26).fork(), _depth + 1).ldelim();
        if (message.totalChildCount != null && $Object.hasOwnProperty.call(message, "totalChildCount") && message.totalChildCount !== 0)
            writer.uint32(/* id 4, wireType 0 =*/32).uint32(message.totalChildCount);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified tree_node_children message, length delimited. Does not implicitly {@link tree_node_children.verify|verify} messages.
     * @function encodeDelimited
     * @memberof tree_node_children
     * @static
     * @param {tree_node_children.$Properties} message tree_node_children message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    tree_node_children.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a tree_node_children message from the specified reader or buffer.
     * @function decode
     * @memberof tree_node_children
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {tree_node_children & tree_node_children.$Shape} tree_node_children
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    tree_node_children.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end = length === $undefined ? reader.len : reader.pos + length, message = _target || new $root.tree_node_children(), value;
        while (reader.pos < end) {
            let start = reader.pos;
            let tag = reader.tag();
            if (tag === _end) {
                _end = $undefined;
                break;
            }
            let wireType = tag & 7;
            switch (tag >>>= 3) {
            case 1: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.bool())
                        message.ok = value;
                    else
                        delete message.ok;
                    continue;
                }
            case 2: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.error = value;
                    else
                        delete message.error;
                    continue;
                }
            case 3: {
                    if (wireType !== 2)
                        break;
                    if (!(message.children && message.children.length))
                        message.children = [];
                    message.children.push($root.tree_node_child.decode(reader, reader.uint32(), $undefined, _depth + 1));
                    continue;
                }
            case 4: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.uint32())
                        message.totalChildCount = value;
                    else
                        delete message.totalChildCount;
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a tree_node_children message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof tree_node_children
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {tree_node_children & tree_node_children.$Shape} tree_node_children
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    tree_node_children.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a tree_node_children message.
     * @function verify
     * @memberof tree_node_children
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    tree_node_children.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.ok != null && $Object.hasOwnProperty.call(message, "ok"))
            if (typeof message.ok !== "boolean")
                return "ok: boolean expected";
        if (message.error != null && $Object.hasOwnProperty.call(message, "error"))
            if (!$util.isString(message.error))
                return "error: string expected";
        if (message.children != null && $Object.hasOwnProperty.call(message, "children")) {
            if (!$Array.isArray(message.children))
                return "children: array expected";
            for (let i = 0; i < message.children.length; ++i) {
                let error = $root.tree_node_child.verify(message.children[i], _depth + 1);
                if (error)
                    return "children." + error;
            }
        }
        if (message.totalChildCount != null && $Object.hasOwnProperty.call(message, "totalChildCount"))
            if (!$util.isInteger(message.totalChildCount))
                return "totalChildCount: integer expected";
        return null;
    };

    /**
     * Creates a tree_node_children message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof tree_node_children
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {tree_node_children} tree_node_children
     */
    tree_node_children.fromObject = function (object, _depth) {
        if (object instanceof $root.tree_node_children)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".tree_node_children: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.tree_node_children();
        if (object.ok != null)
            if (object.ok)
                message.ok = $Boolean(object.ok);
        if (object.error != null)
            if (typeof object.error !== "string" || object.error.length)
                message.error = $String(object.error);
        if (object.children) {
            if (!$Array.isArray(object.children))
                throw $TypeError(".tree_node_children.children: array expected");
            message.children = $Array(object.children.length);
            for (let i = 0; i < object.children.length; ++i) {
                if (!$util.isObject(object.children[i]))
                    throw $TypeError(".tree_node_children.children: object expected");
                message.children[i] = $root.tree_node_child.fromObject(object.children[i], _depth + 1);
            }
        }
        if (object.totalChildCount != null)
            if ($Number(object.totalChildCount) !== 0)
                message.totalChildCount = object.totalChildCount >>> 0;
        return message;
    };

    /**
     * Creates a plain object from a tree_node_children message. Also converts values to other types if specified.
     * @function toObject
     * @memberof tree_node_children
     * @static
     * @param {tree_node_children} message tree_node_children
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    tree_node_children.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.arrays || options.defaults)
            object.children = [];
        if (options.defaults) {
            object.ok = false;
            object.error = "";
            object.totalChildCount = 0;
        }
        if (message.ok != null && $Object.hasOwnProperty.call(message, "ok"))
            object.ok = message.ok;
        if (message.error != null && $Object.hasOwnProperty.call(message, "error"))
            object.error = message.error;
        if (message.children && message.children.length) {
            object.children = $Array(message.children.length);
            for (let j = 0; j < message.children.length; ++j)
                object.children[j] = $root.tree_node_child.toObject(message.children[j], options, _depth + 1);
        }
        if (message.totalChildCount != null && $Object.hasOwnProperty.call(message, "totalChildCount"))
            object.totalChildCount = message.totalChildCount;
        return object;
    };

    /**
     * Converts this tree_node_children to JSON.
     * @function toJSON
     * @memberof tree_node_children
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    tree_node_children.prototype.toJSON = function() {
        return tree_node_children.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for tree_node_children
     * @function getTypeUrl
     * @memberof tree_node_children
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    tree_node_children.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/tree_node_children";
    };

    return tree_node_children;
})();

export const get_node_path_request = $root.get_node_path_request = (() => {

    /**
     * Properties of a get_node_path_request.
     * @typedef {Object} get_node_path_request.$Properties
     * @property {number|null} [nodeId] get_node_path_request nodeId
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a get_node_path_request.
     * @exports Iget_node_path_request
     * @interface Iget_node_path_request
     * @augments get_node_path_request.$Properties
     * @deprecated Use get_node_path_request.$Properties instead.
     */

    /**
     * Shape of a get_node_path_request.
     * @typedef {get_node_path_request.$Properties} get_node_path_request.$Shape
     */

    /**
     * Constructs a new get_node_path_request.
     * @exports get_node_path_request
     * @classdesc Represents a get_node_path_request.
     * @constructor
     * @param {get_node_path_request.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const get_node_path_request = function (properties) {
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * get_node_path_request nodeId.
     * @member {number} nodeId
     * @memberof get_node_path_request
     * @instance
     */
    get_node_path_request.prototype.nodeId = 0;

    /**
     * Creates a new get_node_path_request instance using the specified properties.
     * @function create
     * @memberof get_node_path_request
     * @static
     * @param {get_node_path_request.$Properties=} [properties] Properties to set
     * @returns {get_node_path_request} get_node_path_request instance
     * @type {{
     *   (properties: get_node_path_request.$Shape): get_node_path_request & get_node_path_request.$Shape;
     *   (properties?: get_node_path_request.$Properties): get_node_path_request;
     * }}
     */
    get_node_path_request.create = function(properties) {
        return new get_node_path_request(properties);
    };

    /**
     * Encodes the specified get_node_path_request message. Does not implicitly {@link get_node_path_request.verify|verify} messages.
     * @function encode
     * @memberof get_node_path_request
     * @static
     * @param {get_node_path_request.$Properties} message get_node_path_request message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    get_node_path_request.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.nodeId != null && $Object.hasOwnProperty.call(message, "nodeId") && message.nodeId !== 0)
            writer.uint32(/* id 1, wireType 0 =*/8).uint32(message.nodeId);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified get_node_path_request message, length delimited. Does not implicitly {@link get_node_path_request.verify|verify} messages.
     * @function encodeDelimited
     * @memberof get_node_path_request
     * @static
     * @param {get_node_path_request.$Properties} message get_node_path_request message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    get_node_path_request.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a get_node_path_request message from the specified reader or buffer.
     * @function decode
     * @memberof get_node_path_request
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {get_node_path_request & get_node_path_request.$Shape} get_node_path_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    get_node_path_request.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end = length === $undefined ? reader.len : reader.pos + length, message = _target || new $root.get_node_path_request(), value;
        while (reader.pos < end) {
            let start = reader.pos;
            let tag = reader.tag();
            if (tag === _end) {
                _end = $undefined;
                break;
            }
            let wireType = tag & 7;
            switch (tag >>>= 3) {
            case 1: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.uint32())
                        message.nodeId = value;
                    else
                        delete message.nodeId;
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a get_node_path_request message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof get_node_path_request
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {get_node_path_request & get_node_path_request.$Shape} get_node_path_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    get_node_path_request.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a get_node_path_request message.
     * @function verify
     * @memberof get_node_path_request
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    get_node_path_request.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.nodeId != null && $Object.hasOwnProperty.call(message, "nodeId"))
            if (!$util.isInteger(message.nodeId))
                return "nodeId: integer expected";
        return null;
    };

    /**
     * Creates a get_node_path_request message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof get_node_path_request
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {get_node_path_request} get_node_path_request
     */
    get_node_path_request.fromObject = function (object, _depth) {
        if (object instanceof $root.get_node_path_request)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".get_node_path_request: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.get_node_path_request();
        if (object.nodeId != null)
            if ($Number(object.nodeId) !== 0)
                message.nodeId = object.nodeId >>> 0;
        return message;
    };

    /**
     * Creates a plain object from a get_node_path_request message. Also converts values to other types if specified.
     * @function toObject
     * @memberof get_node_path_request
     * @static
     * @param {get_node_path_request} message get_node_path_request
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    get_node_path_request.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.defaults)
            object.nodeId = 0;
        if (message.nodeId != null && $Object.hasOwnProperty.call(message, "nodeId"))
            object.nodeId = message.nodeId;
        return object;
    };

    /**
     * Converts this get_node_path_request to JSON.
     * @function toJSON
     * @memberof get_node_path_request
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    get_node_path_request.prototype.toJSON = function() {
        return get_node_path_request.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for get_node_path_request
     * @function getTypeUrl
     * @memberof get_node_path_request
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    get_node_path_request.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/get_node_path_request";
    };

    return get_node_path_request;
})();

export const node_path_result = $root.node_path_result = (() => {

    /**
     * Properties of a node_path_result.
     * @typedef {Object} node_path_result.$Properties
     * @property {boolean|null} [ok] node_path_result ok
     * @property {string|null} [path] node_path_result path
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a node_path_result.
     * @exports Inode_path_result
     * @interface Inode_path_result
     * @augments node_path_result.$Properties
     * @deprecated Use node_path_result.$Properties instead.
     */

    /**
     * Shape of a node_path_result.
     * @typedef {node_path_result.$Properties} node_path_result.$Shape
     */

    /**
     * Constructs a new node_path_result.
     * @exports node_path_result
     * @classdesc Represents a node_path_result.
     * @constructor
     * @param {node_path_result.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const node_path_result = function (properties) {
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * node_path_result ok.
     * @member {boolean} ok
     * @memberof node_path_result
     * @instance
     */
    node_path_result.prototype.ok = false;

    /**
     * node_path_result path.
     * @member {string} path
     * @memberof node_path_result
     * @instance
     */
    node_path_result.prototype.path = "";

    /**
     * Creates a new node_path_result instance using the specified properties.
     * @function create
     * @memberof node_path_result
     * @static
     * @param {node_path_result.$Properties=} [properties] Properties to set
     * @returns {node_path_result} node_path_result instance
     * @type {{
     *   (properties: node_path_result.$Shape): node_path_result & node_path_result.$Shape;
     *   (properties?: node_path_result.$Properties): node_path_result;
     * }}
     */
    node_path_result.create = function(properties) {
        return new node_path_result(properties);
    };

    /**
     * Encodes the specified node_path_result message. Does not implicitly {@link node_path_result.verify|verify} messages.
     * @function encode
     * @memberof node_path_result
     * @static
     * @param {node_path_result.$Properties} message node_path_result message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    node_path_result.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.ok != null && $Object.hasOwnProperty.call(message, "ok") && message.ok !== false)
            writer.uint32(/* id 1, wireType 0 =*/8).bool(message.ok);
        if (message.path != null && $Object.hasOwnProperty.call(message, "path") && message.path !== "")
            writer.uint32(/* id 2, wireType 2 =*/18).string(message.path);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified node_path_result message, length delimited. Does not implicitly {@link node_path_result.verify|verify} messages.
     * @function encodeDelimited
     * @memberof node_path_result
     * @static
     * @param {node_path_result.$Properties} message node_path_result message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    node_path_result.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a node_path_result message from the specified reader or buffer.
     * @function decode
     * @memberof node_path_result
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {node_path_result & node_path_result.$Shape} node_path_result
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    node_path_result.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end = length === $undefined ? reader.len : reader.pos + length, message = _target || new $root.node_path_result(), value;
        while (reader.pos < end) {
            let start = reader.pos;
            let tag = reader.tag();
            if (tag === _end) {
                _end = $undefined;
                break;
            }
            let wireType = tag & 7;
            switch (tag >>>= 3) {
            case 1: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.bool())
                        message.ok = value;
                    else
                        delete message.ok;
                    continue;
                }
            case 2: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.path = value;
                    else
                        delete message.path;
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a node_path_result message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof node_path_result
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {node_path_result & node_path_result.$Shape} node_path_result
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    node_path_result.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a node_path_result message.
     * @function verify
     * @memberof node_path_result
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    node_path_result.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.ok != null && $Object.hasOwnProperty.call(message, "ok"))
            if (typeof message.ok !== "boolean")
                return "ok: boolean expected";
        if (message.path != null && $Object.hasOwnProperty.call(message, "path"))
            if (!$util.isString(message.path))
                return "path: string expected";
        return null;
    };

    /**
     * Creates a node_path_result message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof node_path_result
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {node_path_result} node_path_result
     */
    node_path_result.fromObject = function (object, _depth) {
        if (object instanceof $root.node_path_result)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".node_path_result: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.node_path_result();
        if (object.ok != null)
            if (object.ok)
                message.ok = $Boolean(object.ok);
        if (object.path != null)
            if (typeof object.path !== "string" || object.path.length)
                message.path = $String(object.path);
        return message;
    };

    /**
     * Creates a plain object from a node_path_result message. Also converts values to other types if specified.
     * @function toObject
     * @memberof node_path_result
     * @static
     * @param {node_path_result} message node_path_result
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    node_path_result.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.defaults) {
            object.ok = false;
            object.path = "";
        }
        if (message.ok != null && $Object.hasOwnProperty.call(message, "ok"))
            object.ok = message.ok;
        if (message.path != null && $Object.hasOwnProperty.call(message, "path"))
            object.path = message.path;
        return object;
    };

    /**
     * Converts this node_path_result to JSON.
     * @function toJSON
     * @memberof node_path_result
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    node_path_result.prototype.toJSON = function() {
        return node_path_result.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for node_path_result
     * @function getTypeUrl
     * @memberof node_path_result
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    node_path_result.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/node_path_result";
    };

    return node_path_result;
})();

export const path_request = $root.path_request = (() => {

    /**
     * Properties of a path_request.
     * @typedef {Object} path_request.$Properties
     * @property {string|null} [path] path_request path
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a path_request.
     * @exports Ipath_request
     * @interface Ipath_request
     * @augments path_request.$Properties
     * @deprecated Use path_request.$Properties instead.
     */

    /**
     * Shape of a path_request.
     * @typedef {path_request.$Properties} path_request.$Shape
     */

    /**
     * Constructs a new path_request.
     * @exports path_request
     * @classdesc Represents a path_request.
     * @constructor
     * @param {path_request.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const path_request = function (properties) {
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * path_request path.
     * @member {string} path
     * @memberof path_request
     * @instance
     */
    path_request.prototype.path = "";

    /**
     * Creates a new path_request instance using the specified properties.
     * @function create
     * @memberof path_request
     * @static
     * @param {path_request.$Properties=} [properties] Properties to set
     * @returns {path_request} path_request instance
     * @type {{
     *   (properties: path_request.$Shape): path_request & path_request.$Shape;
     *   (properties?: path_request.$Properties): path_request;
     * }}
     */
    path_request.create = function(properties) {
        return new path_request(properties);
    };

    /**
     * Encodes the specified path_request message. Does not implicitly {@link path_request.verify|verify} messages.
     * @function encode
     * @memberof path_request
     * @static
     * @param {path_request.$Properties} message path_request message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    path_request.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.path != null && $Object.hasOwnProperty.call(message, "path") && message.path !== "")
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.path);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified path_request message, length delimited. Does not implicitly {@link path_request.verify|verify} messages.
     * @function encodeDelimited
     * @memberof path_request
     * @static
     * @param {path_request.$Properties} message path_request message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    path_request.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a path_request message from the specified reader or buffer.
     * @function decode
     * @memberof path_request
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {path_request & path_request.$Shape} path_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    path_request.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end = length === $undefined ? reader.len : reader.pos + length, message = _target || new $root.path_request(), value;
        while (reader.pos < end) {
            let start = reader.pos;
            let tag = reader.tag();
            if (tag === _end) {
                _end = $undefined;
                break;
            }
            let wireType = tag & 7;
            switch (tag >>>= 3) {
            case 1: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.path = value;
                    else
                        delete message.path;
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a path_request message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof path_request
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {path_request & path_request.$Shape} path_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    path_request.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a path_request message.
     * @function verify
     * @memberof path_request
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    path_request.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.path != null && $Object.hasOwnProperty.call(message, "path"))
            if (!$util.isString(message.path))
                return "path: string expected";
        return null;
    };

    /**
     * Creates a path_request message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof path_request
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {path_request} path_request
     */
    path_request.fromObject = function (object, _depth) {
        if (object instanceof $root.path_request)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".path_request: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.path_request();
        if (object.path != null)
            if (typeof object.path !== "string" || object.path.length)
                message.path = $String(object.path);
        return message;
    };

    /**
     * Creates a plain object from a path_request message. Also converts values to other types if specified.
     * @function toObject
     * @memberof path_request
     * @static
     * @param {path_request} message path_request
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    path_request.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.defaults)
            object.path = "";
        if (message.path != null && $Object.hasOwnProperty.call(message, "path"))
            object.path = message.path;
        return object;
    };

    /**
     * Converts this path_request to JSON.
     * @function toJSON
     * @memberof path_request
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    path_request.prototype.toJSON = function() {
        return path_request.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for path_request
     * @function getTypeUrl
     * @memberof path_request
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    path_request.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/path_request";
    };

    return path_request;
})();

export const op_result = $root.op_result = (() => {

    /**
     * Properties of an op_result.
     * @typedef {Object} op_result.$Properties
     * @property {boolean|null} [ok] op_result ok
     * @property {string|null} [error] op_result error
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of an op_result.
     * @exports Iop_result
     * @interface Iop_result
     * @augments op_result.$Properties
     * @deprecated Use op_result.$Properties instead.
     */

    /**
     * Shape of an op_result.
     * @typedef {op_result.$Properties} op_result.$Shape
     */

    /**
     * Constructs a new op_result.
     * @exports op_result
     * @classdesc Represents an op_result.
     * @constructor
     * @param {op_result.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const op_result = function (properties) {
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * op_result ok.
     * @member {boolean} ok
     * @memberof op_result
     * @instance
     */
    op_result.prototype.ok = false;

    /**
     * op_result error.
     * @member {string} error
     * @memberof op_result
     * @instance
     */
    op_result.prototype.error = "";

    /**
     * Creates a new op_result instance using the specified properties.
     * @function create
     * @memberof op_result
     * @static
     * @param {op_result.$Properties=} [properties] Properties to set
     * @returns {op_result} op_result instance
     * @type {{
     *   (properties: op_result.$Shape): op_result & op_result.$Shape;
     *   (properties?: op_result.$Properties): op_result;
     * }}
     */
    op_result.create = function(properties) {
        return new op_result(properties);
    };

    /**
     * Encodes the specified op_result message. Does not implicitly {@link op_result.verify|verify} messages.
     * @function encode
     * @memberof op_result
     * @static
     * @param {op_result.$Properties} message op_result message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    op_result.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.ok != null && $Object.hasOwnProperty.call(message, "ok") && message.ok !== false)
            writer.uint32(/* id 1, wireType 0 =*/8).bool(message.ok);
        if (message.error != null && $Object.hasOwnProperty.call(message, "error") && message.error !== "")
            writer.uint32(/* id 2, wireType 2 =*/18).string(message.error);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified op_result message, length delimited. Does not implicitly {@link op_result.verify|verify} messages.
     * @function encodeDelimited
     * @memberof op_result
     * @static
     * @param {op_result.$Properties} message op_result message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    op_result.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes an op_result message from the specified reader or buffer.
     * @function decode
     * @memberof op_result
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {op_result & op_result.$Shape} op_result
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    op_result.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end = length === $undefined ? reader.len : reader.pos + length, message = _target || new $root.op_result(), value;
        while (reader.pos < end) {
            let start = reader.pos;
            let tag = reader.tag();
            if (tag === _end) {
                _end = $undefined;
                break;
            }
            let wireType = tag & 7;
            switch (tag >>>= 3) {
            case 1: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.bool())
                        message.ok = value;
                    else
                        delete message.ok;
                    continue;
                }
            case 2: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.error = value;
                    else
                        delete message.error;
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes an op_result message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof op_result
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {op_result & op_result.$Shape} op_result
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    op_result.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies an op_result message.
     * @function verify
     * @memberof op_result
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    op_result.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.ok != null && $Object.hasOwnProperty.call(message, "ok"))
            if (typeof message.ok !== "boolean")
                return "ok: boolean expected";
        if (message.error != null && $Object.hasOwnProperty.call(message, "error"))
            if (!$util.isString(message.error))
                return "error: string expected";
        return null;
    };

    /**
     * Creates an op_result message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof op_result
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {op_result} op_result
     */
    op_result.fromObject = function (object, _depth) {
        if (object instanceof $root.op_result)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".op_result: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.op_result();
        if (object.ok != null)
            if (object.ok)
                message.ok = $Boolean(object.ok);
        if (object.error != null)
            if (typeof object.error !== "string" || object.error.length)
                message.error = $String(object.error);
        return message;
    };

    /**
     * Creates a plain object from an op_result message. Also converts values to other types if specified.
     * @function toObject
     * @memberof op_result
     * @static
     * @param {op_result} message op_result
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    op_result.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.defaults) {
            object.ok = false;
            object.error = "";
        }
        if (message.ok != null && $Object.hasOwnProperty.call(message, "ok"))
            object.ok = message.ok;
        if (message.error != null && $Object.hasOwnProperty.call(message, "error"))
            object.error = message.error;
        return object;
    };

    /**
     * Converts this op_result to JSON.
     * @function toJSON
     * @memberof op_result
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    op_result.prototype.toJSON = function() {
        return op_result.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for op_result
     * @function getTypeUrl
     * @memberof op_result
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    op_result.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/op_result";
    };

    return op_result;
})();

export const pick_folder_result = $root.pick_folder_result = (() => {

    /**
     * Properties of a pick_folder_result.
     * @typedef {Object} pick_folder_result.$Properties
     * @property {pick_folder_result.status|null} [result] pick_folder_result result
     * @property {string|null} [path] pick_folder_result path
     * @property {string|null} [error] pick_folder_result error
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a pick_folder_result.
     * @exports Ipick_folder_result
     * @interface Ipick_folder_result
     * @augments pick_folder_result.$Properties
     * @deprecated Use pick_folder_result.$Properties instead.
     */

    /**
     * Shape of a pick_folder_result.
     * @typedef {pick_folder_result.$Properties} pick_folder_result.$Shape
     */

    /**
     * Constructs a new pick_folder_result.
     * @exports pick_folder_result
     * @classdesc Represents a pick_folder_result.
     * @constructor
     * @param {pick_folder_result.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const pick_folder_result = function (properties) {
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * pick_folder_result result.
     * @member {pick_folder_result.status} result
     * @memberof pick_folder_result
     * @instance
     */
    pick_folder_result.prototype.result = 0;

    /**
     * pick_folder_result path.
     * @member {string} path
     * @memberof pick_folder_result
     * @instance
     */
    pick_folder_result.prototype.path = "";

    /**
     * pick_folder_result error.
     * @member {string} error
     * @memberof pick_folder_result
     * @instance
     */
    pick_folder_result.prototype.error = "";

    /**
     * Creates a new pick_folder_result instance using the specified properties.
     * @function create
     * @memberof pick_folder_result
     * @static
     * @param {pick_folder_result.$Properties=} [properties] Properties to set
     * @returns {pick_folder_result} pick_folder_result instance
     * @type {{
     *   (properties: pick_folder_result.$Shape): pick_folder_result & pick_folder_result.$Shape;
     *   (properties?: pick_folder_result.$Properties): pick_folder_result;
     * }}
     */
    pick_folder_result.create = function(properties) {
        return new pick_folder_result(properties);
    };

    /**
     * Encodes the specified pick_folder_result message. Does not implicitly {@link pick_folder_result.verify|verify} messages.
     * @function encode
     * @memberof pick_folder_result
     * @static
     * @param {pick_folder_result.$Properties} message pick_folder_result message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    pick_folder_result.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.result != null && $Object.hasOwnProperty.call(message, "result") && message.result !== 0)
            writer.uint32(/* id 1, wireType 0 =*/8).int32(message.result);
        if (message.path != null && $Object.hasOwnProperty.call(message, "path") && message.path !== "")
            writer.uint32(/* id 2, wireType 2 =*/18).string(message.path);
        if (message.error != null && $Object.hasOwnProperty.call(message, "error") && message.error !== "")
            writer.uint32(/* id 3, wireType 2 =*/26).string(message.error);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified pick_folder_result message, length delimited. Does not implicitly {@link pick_folder_result.verify|verify} messages.
     * @function encodeDelimited
     * @memberof pick_folder_result
     * @static
     * @param {pick_folder_result.$Properties} message pick_folder_result message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    pick_folder_result.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a pick_folder_result message from the specified reader or buffer.
     * @function decode
     * @memberof pick_folder_result
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {pick_folder_result & pick_folder_result.$Shape} pick_folder_result
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    pick_folder_result.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end = length === $undefined ? reader.len : reader.pos + length, message = _target || new $root.pick_folder_result(), value;
        while (reader.pos < end) {
            let start = reader.pos;
            let tag = reader.tag();
            if (tag === _end) {
                _end = $undefined;
                break;
            }
            let wireType = tag & 7;
            switch (tag >>>= 3) {
            case 1: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.int32())
                        message.result = value;
                    else
                        delete message.result;
                    continue;
                }
            case 2: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.path = value;
                    else
                        delete message.path;
                    continue;
                }
            case 3: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.error = value;
                    else
                        delete message.error;
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a pick_folder_result message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof pick_folder_result
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {pick_folder_result & pick_folder_result.$Shape} pick_folder_result
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    pick_folder_result.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a pick_folder_result message.
     * @function verify
     * @memberof pick_folder_result
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    pick_folder_result.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.result != null && $Object.hasOwnProperty.call(message, "result"))
            if (typeof message.result !== "number" || (message.result | 0) !== message.result)
                return "result: enum value expected";
        if (message.path != null && $Object.hasOwnProperty.call(message, "path"))
            if (!$util.isString(message.path))
                return "path: string expected";
        if (message.error != null && $Object.hasOwnProperty.call(message, "error"))
            if (!$util.isString(message.error))
                return "error: string expected";
        return null;
    };

    /**
     * Creates a pick_folder_result message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof pick_folder_result
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {pick_folder_result} pick_folder_result
     */
    pick_folder_result.fromObject = function (object, _depth) {
        if (object instanceof $root.pick_folder_result)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".pick_folder_result: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.pick_folder_result();
        if (object.result !== 0 && (typeof object.result !== "string" || $root.pick_folder_result.status[object.result] !== 0))
            switch (object.result) {
            case "OK":
            case 0:
                message.result = 0;
                break;
            case "CANCELLED":
            case 1:
                message.result = 1;
                break;
            case "UNAVAILABLE":
            case 2:
                message.result = 2;
                break;
            case "ERROR":
            case 3:
                message.result = 3;
                break;
            default:
                if (typeof object.result === "number" && (object.result | 0) === object.result)
                    message.result = object.result;
            }
        if (object.path != null)
            if (typeof object.path !== "string" || object.path.length)
                message.path = $String(object.path);
        if (object.error != null)
            if (typeof object.error !== "string" || object.error.length)
                message.error = $String(object.error);
        return message;
    };

    /**
     * Creates a plain object from a pick_folder_result message. Also converts values to other types if specified.
     * @function toObject
     * @memberof pick_folder_result
     * @static
     * @param {pick_folder_result} message pick_folder_result
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    pick_folder_result.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.defaults) {
            object.result = options.enums === $String ? "OK" : 0;
            object.path = "";
            object.error = "";
        }
        if (message.result != null && $Object.hasOwnProperty.call(message, "result"))
            object.result = options.enums === $String ? $root.pick_folder_result.status[message.result] === $undefined ? message.result : $root.pick_folder_result.status[message.result] : message.result;
        if (message.path != null && $Object.hasOwnProperty.call(message, "path"))
            object.path = message.path;
        if (message.error != null && $Object.hasOwnProperty.call(message, "error"))
            object.error = message.error;
        return object;
    };

    /**
     * Converts this pick_folder_result to JSON.
     * @function toJSON
     * @memberof pick_folder_result
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    pick_folder_result.prototype.toJSON = function() {
        return pick_folder_result.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for pick_folder_result
     * @function getTypeUrl
     * @memberof pick_folder_result
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    pick_folder_result.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/pick_folder_result";
    };

    /**
     * status enum.
     * @name pick_folder_result.status
     * @enum {number}
     * @property {number} OK=0 OK value
     * @property {number} CANCELLED=1 CANCELLED value
     * @property {number} UNAVAILABLE=2 UNAVAILABLE value
     * @property {number} ERROR=3 ERROR value
     */
    pick_folder_result.status = (function() {
        const valuesById = $Object.create(null), values = $Object.create(valuesById);
        values[valuesById[0] = "OK"] = 0;
        values[valuesById[1] = "CANCELLED"] = 1;
        values[valuesById[2] = "UNAVAILABLE"] = 2;
        values[valuesById[3] = "ERROR"] = 3;
        return values;
    })();

    return pick_folder_result;
})();

export {
  $root as default
};
