/*eslint-disable block-scoped-var, id-length, no-control-regex, no-magic-numbers, no-mixed-operators, no-prototype-builtins, no-redeclare, no-shadow, no-var, sort-vars, default-case, jsdoc/require-param*/
import $protobuf from "protobufjs/minimal.js";

// Common aliases
const $Reader = $protobuf.Reader, $Writer = $protobuf.Writer, $util = $protobuf.util;

if ($Reader && $Reader.prototype) {
    if (!$Reader.prototype.tag) $Reader.prototype.tag = $Reader.prototype.uint32;
    if (!$Reader.prototype.stringVerify) $Reader.prototype.stringVerify = $Reader.prototype.string;
    if (!$Reader.prototype.raw) {
        $Reader.prototype.raw = function(start, end) {
            return (this.buf && this.buf.subarray) ? this.buf.subarray(start, end) : (this.buf ? this.buf.slice(start, end) : new Uint8Array(0));
        };
    }
}
if ($Writer && $Writer.prototype) {
    if (!$Writer.prototype.tag) {
        $Writer.prototype.tag = function(fieldNo, type) {
            return this.uint32((fieldNo << 3 | type) >>> 0);
        };
    }
    if (!$Writer.prototype.stringVerify) $Writer.prototype.stringVerify = $Writer.prototype.string;
    if (!$Writer.prototype.raw) {
        $Writer.prototype.raw = function(bytes) {
            return bytes ? this.bytes(bytes) : this;
        };
    }
}
const $Object = $util.global.Object, $undefined = $util.global.undefined, $Error = $util.global.Error, $RangeError = $util.global.RangeError, $TypeError = $util.global.TypeError, $String = $util.global.String, $Array = $util.global.Array, $Number = $util.global.Number, $parseInt = $util.global.parseInt, $BigInt = $util.global.BigInt, $isFinite = $util.global.isFinite;

// Exported root namespace
const $root = $protobuf.roots["default"] || ($protobuf.roots["default"] = {});

export const gs_info = $root.gs_info = (() => {

    /**
     * Properties of a gs_info.
     * @typedef {Object} gs_info.$Properties
     * @property {string|null} [version] gs_info version
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a gs_info.
     * @exports Igs_info
     * @interface Igs_info
     * @augments gs_info.$Properties
     * @deprecated Use gs_info.$Properties instead.
     */

    /**
     * Shape of a gs_info.
     * @typedef {gs_info.$Properties} gs_info.$Shape
     */

    /**
     * Constructs a new gs_info.
     * @exports gs_info
     * @classdesc Represents a gs_info.
     * @constructor
     * @param {gs_info.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const gs_info = function (properties) {
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * gs_info version.
     * @member {string} version
     * @memberof gs_info
     * @instance
     */
    gs_info.prototype.version = "";

    /**
     * Creates a new gs_info instance using the specified properties.
     * @function create
     * @memberof gs_info
     * @static
     * @param {gs_info.$Properties=} [properties] Properties to set
     * @returns {gs_info} gs_info instance
     * @type {{
     *   (properties: gs_info.$Shape): gs_info & gs_info.$Shape;
     *   (properties?: gs_info.$Properties): gs_info;
     * }}
     */
    gs_info.create = function(properties) {
        return new gs_info(properties);
    };

    /**
     * Encodes the specified gs_info message. Does not implicitly {@link gs_info.verify|verify} messages.
     * @function encode
     * @memberof gs_info
     * @static
     * @param {gs_info.$Properties} message gs_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_info.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.version != null && $Object.hasOwnProperty.call(message, "version") && message.version !== "")
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.version);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified gs_info message, length delimited. Does not implicitly {@link gs_info.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_info
     * @static
     * @param {gs_info.$Properties} message gs_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_info.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a gs_info message from the specified reader or buffer.
     * @function decode
     * @memberof gs_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_info & gs_info.$Shape} gs_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_info.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end, message, value;
        if (length === $undefined)
            end = reader.len;
        else {
            end = reader.pos + length;
            if (end > reader.len)
                throw $RangeError("index out of range");
            length = reader.len;
            reader.len = end;
        }
        message = _target || new $root.gs_info();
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
                        message.version = value;
                    else
                        delete message.version;
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (length !== $undefined) {
            if (reader.pos !== end)
                throw $RangeError("index out of range");
            reader.len = length;
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a gs_info message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_info & gs_info.$Shape} gs_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_info.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a gs_info message.
     * @function verify
     * @memberof gs_info
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    gs_info.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.version != null && $Object.hasOwnProperty.call(message, "version"))
            if (!$util.isString(message.version))
                return "version: string expected";
        return null;
    };

    /**
     * Creates a gs_info message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof gs_info
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {gs_info} gs_info
     */
    gs_info.fromObject = function (object, _depth) {
        if (object instanceof $root.gs_info)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".gs_info: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.gs_info();
        if (object.version != null)
            if (typeof object.version !== "string" || object.version.length)
                message.version = $String(object.version);
        return message;
    };

    /**
     * Creates a plain object from a gs_info message. Also converts values to other types if specified.
     * @function toObject
     * @memberof gs_info
     * @static
     * @param {gs_info} message gs_info
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    gs_info.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.defaults)
            object.version = "";
        if (message.version != null && $Object.hasOwnProperty.call(message, "version"))
            object.version = message.version;
        return object;
    };

    /**
     * Converts this gs_info to JSON.
     * @function toJSON
     * @memberof gs_info
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    gs_info.prototype.toJSON = function() {
        return gs_info.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for gs_info
     * @function getTypeUrl
     * @memberof gs_info
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    gs_info.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/gs_info";
    };

    return gs_info;
})();

export const gs_capability = $root.gs_capability = (() => {

    /**
     * Properties of a gs_capability.
     * @typedef {Object} gs_capability.$Properties
     * @property {string|null} [name] gs_capability name
     * @property {string|null} [features] gs_capability features
     * @property {Object.<string,string>|null} [fields] gs_capability fields
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a gs_capability.
     * @exports Igs_capability
     * @interface Igs_capability
     * @augments gs_capability.$Properties
     * @deprecated Use gs_capability.$Properties instead.
     */

    /**
     * Shape of a gs_capability.
     * @typedef {gs_capability.$Properties} gs_capability.$Shape
     */

    /**
     * Constructs a new gs_capability.
     * @exports gs_capability
     * @classdesc Represents a gs_capability.
     * @constructor
     * @param {gs_capability.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const gs_capability = function (properties) {
        this.fields = {};
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * gs_capability name.
     * @member {string} name
     * @memberof gs_capability
     * @instance
     */
    gs_capability.prototype.name = "";

    /**
     * gs_capability features.
     * @member {string} features
     * @memberof gs_capability
     * @instance
     */
    gs_capability.prototype.features = "";

    /**
     * gs_capability fields.
     * @member {Object.<string,string>} fields
     * @memberof gs_capability
     * @instance
     */
    gs_capability.prototype.fields = $util.emptyObject;

    /**
     * Creates a new gs_capability instance using the specified properties.
     * @function create
     * @memberof gs_capability
     * @static
     * @param {gs_capability.$Properties=} [properties] Properties to set
     * @returns {gs_capability} gs_capability instance
     * @type {{
     *   (properties: gs_capability.$Shape): gs_capability & gs_capability.$Shape;
     *   (properties?: gs_capability.$Properties): gs_capability;
     * }}
     */
    gs_capability.create = function(properties) {
        return new gs_capability(properties);
    };

    /**
     * Encodes the specified gs_capability message. Does not implicitly {@link gs_capability.verify|verify} messages.
     * @function encode
     * @memberof gs_capability
     * @static
     * @param {gs_capability.$Properties} message gs_capability message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_capability.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.name != null && $Object.hasOwnProperty.call(message, "name") && message.name !== "")
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.name);
        if (message.fields != null && $Object.hasOwnProperty.call(message, "fields"))
            for (let keys = $Object.keys(message.fields), i = 0; i < keys.length; ++i)
                writer.uint32(/* id 2, wireType 2 =*/18).fork().uint32(/* id 1, wireType 2 =*/10).string(keys[i]).uint32(/* id 2, wireType 2 =*/18).string(message.fields[keys[i]]).ldelim();
        if (message.features != null && $Object.hasOwnProperty.call(message, "features") && message.features !== "")
            writer.uint32(/* id 3, wireType 2 =*/26).string(message.features);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified gs_capability message, length delimited. Does not implicitly {@link gs_capability.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_capability
     * @static
     * @param {gs_capability.$Properties} message gs_capability message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_capability.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a gs_capability message from the specified reader or buffer.
     * @function decode
     * @memberof gs_capability
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_capability & gs_capability.$Shape} gs_capability
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_capability.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end, message, key, value;
        if (length === $undefined)
            end = reader.len;
        else {
            end = reader.pos + length;
            if (end > reader.len)
                throw $RangeError("index out of range");
            length = reader.len;
            reader.len = end;
        }
        message = _target || new $root.gs_capability();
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
                        message.name = value;
                    else
                        delete message.name;
                    continue;
                }
            case 3: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.features = value;
                    else
                        delete message.features;
                    continue;
                }
            case 2: {
                    if (wireType !== 2)
                        break;
                    if (message.fields === $util.emptyObject)
                        message.fields = {};
                    let end2 = reader.uint32() + reader.pos;
                    if (end2 > reader.len)
                        throw $RangeError("index out of range");
                    reader.len = end2;
                    key = "";
                    value = "";
                    while (reader.pos < end2) {
                        let tag2 = reader.tag();
                        wireType = tag2 & 7;
                        switch (tag2 >>>= 3) {
                        case 1:
                            if (wireType !== 2)
                                break;
                            key = reader.stringVerify();
                            continue;
                        case 2:
                            if (wireType !== 2)
                                break;
                            value = reader.stringVerify();
                            continue;
                        }
                        reader.skipType(wireType, _depth, tag2);
                    }
                    if (reader.pos !== end2)
                        throw $RangeError("index out of range");
                    reader.len = end;
                    if (key === "__proto__")
                        $util.makeProp(message.fields, key);
                    message.fields[key] = value;
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (length !== $undefined) {
            if (reader.pos !== end)
                throw $RangeError("index out of range");
            reader.len = length;
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a gs_capability message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_capability
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_capability & gs_capability.$Shape} gs_capability
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_capability.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a gs_capability message.
     * @function verify
     * @memberof gs_capability
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    gs_capability.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.name != null && $Object.hasOwnProperty.call(message, "name"))
            if (!$util.isString(message.name))
                return "name: string expected";
        if (message.features != null && $Object.hasOwnProperty.call(message, "features"))
            if (!$util.isString(message.features))
                return "features: string expected";
        if (message.fields != null && $Object.hasOwnProperty.call(message, "fields")) {
            if (!$util.isObject(message.fields))
                return "fields: object expected";
            let key = $Object.keys(message.fields);
            for (let i = 0; i < key.length; ++i)
                if (!$util.isString(message.fields[key[i]]))
                    return "fields: string{k:string} expected";
        }
        return null;
    };

    /**
     * Creates a gs_capability message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof gs_capability
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {gs_capability} gs_capability
     */
    gs_capability.fromObject = function (object, _depth) {
        if (object instanceof $root.gs_capability)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".gs_capability: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.gs_capability();
        if (object.name != null)
            if (typeof object.name !== "string" || object.name.length)
                message.name = $String(object.name);
        if (object.features != null)
            if (typeof object.features !== "string" || object.features.length)
                message.features = $String(object.features);
        if (object.fields) {
            if (!$util.isObject(object.fields))
                throw $TypeError(".gs_capability.fields: object expected");
            message.fields = {};
            for (let keys = $Object.keys(object.fields), i = 0; i < keys.length; ++i) {
                if (keys[i] === "__proto__")
                    $util.makeProp(message.fields, keys[i]);
                message.fields[keys[i]] = $String(object.fields[keys[i]]);
            }
        }
        return message;
    };

    /**
     * Creates a plain object from a gs_capability message. Also converts values to other types if specified.
     * @function toObject
     * @memberof gs_capability
     * @static
     * @param {gs_capability} message gs_capability
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    gs_capability.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.objects || options.defaults)
            object.fields = {};
        if (options.defaults) {
            object.name = "";
            object.features = "";
        }
        if (message.name != null && $Object.hasOwnProperty.call(message, "name"))
            object.name = message.name;
        let keys2;
        if (message.fields && (keys2 = $Object.keys(message.fields)).length) {
            object.fields = {};
            for (let j = 0; j < keys2.length; ++j) {
                if (keys2[j] === "__proto__")
                    $util.makeProp(object.fields, keys2[j]);
                object.fields[keys2[j]] = message.fields[keys2[j]];
            }
        }
        if (message.features != null && $Object.hasOwnProperty.call(message, "features"))
            object.features = message.features;
        return object;
    };

    /**
     * Converts this gs_capability to JSON.
     * @function toJSON
     * @memberof gs_capability
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    gs_capability.prototype.toJSON = function() {
        return gs_capability.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for gs_capability
     * @function getTypeUrl
     * @memberof gs_capability
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    gs_capability.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/gs_capability";
    };

    return gs_capability;
})();

export const gs_pad_info = $root.gs_pad_info = (() => {

    /**
     * Properties of a gs_pad_info.
     * @typedef {Object} gs_pad_info.$Properties
     * @property {string|null} [name] gs_pad_info name
     * @property {string|null} [presence] gs_pad_info presence
     * @property {string|null} [direction] gs_pad_info direction
     * @property {Array.<gs_capability.$Properties>|null} [caps] gs_pad_info caps
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a gs_pad_info.
     * @exports Igs_pad_info
     * @interface Igs_pad_info
     * @augments gs_pad_info.$Properties
     * @deprecated Use gs_pad_info.$Properties instead.
     */

    /**
     * Shape of a gs_pad_info.
     * @typedef {gs_pad_info.$Properties} gs_pad_info.$Shape
     */

    /**
     * Constructs a new gs_pad_info.
     * @exports gs_pad_info
     * @classdesc Represents a gs_pad_info.
     * @constructor
     * @param {gs_pad_info.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const gs_pad_info = function (properties) {
        this.caps = [];
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * gs_pad_info name.
     * @member {string} name
     * @memberof gs_pad_info
     * @instance
     */
    gs_pad_info.prototype.name = "";

    /**
     * gs_pad_info presence.
     * @member {string} presence
     * @memberof gs_pad_info
     * @instance
     */
    gs_pad_info.prototype.presence = "";

    /**
     * gs_pad_info direction.
     * @member {string} direction
     * @memberof gs_pad_info
     * @instance
     */
    gs_pad_info.prototype.direction = "";

    /**
     * gs_pad_info caps.
     * @member {Array.<gs_capability.$Properties>} caps
     * @memberof gs_pad_info
     * @instance
     */
    gs_pad_info.prototype.caps = $util.emptyArray;

    /**
     * Creates a new gs_pad_info instance using the specified properties.
     * @function create
     * @memberof gs_pad_info
     * @static
     * @param {gs_pad_info.$Properties=} [properties] Properties to set
     * @returns {gs_pad_info} gs_pad_info instance
     * @type {{
     *   (properties: gs_pad_info.$Shape): gs_pad_info & gs_pad_info.$Shape;
     *   (properties?: gs_pad_info.$Properties): gs_pad_info;
     * }}
     */
    gs_pad_info.create = function(properties) {
        return new gs_pad_info(properties);
    };

    /**
     * Encodes the specified gs_pad_info message. Does not implicitly {@link gs_pad_info.verify|verify} messages.
     * @function encode
     * @memberof gs_pad_info
     * @static
     * @param {gs_pad_info.$Properties} message gs_pad_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_pad_info.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.name != null && $Object.hasOwnProperty.call(message, "name") && message.name !== "")
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.name);
        if (message.presence != null && $Object.hasOwnProperty.call(message, "presence") && message.presence !== "")
            writer.uint32(/* id 2, wireType 2 =*/18).string(message.presence);
        if (message.direction != null && $Object.hasOwnProperty.call(message, "direction") && message.direction !== "")
            writer.uint32(/* id 3, wireType 2 =*/26).string(message.direction);
        if (message.caps != null && message.caps.length)
            for (let i = 0; i < message.caps.length; ++i)
                $root.gs_capability.encode(message.caps[i], writer.uint32(/* id 4, wireType 2 =*/34).fork(), _depth + 1).ldelim();
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified gs_pad_info message, length delimited. Does not implicitly {@link gs_pad_info.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_pad_info
     * @static
     * @param {gs_pad_info.$Properties} message gs_pad_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_pad_info.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a gs_pad_info message from the specified reader or buffer.
     * @function decode
     * @memberof gs_pad_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_pad_info & gs_pad_info.$Shape} gs_pad_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_pad_info.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end, message, value;
        if (length === $undefined)
            end = reader.len;
        else {
            end = reader.pos + length;
            if (end > reader.len)
                throw $RangeError("index out of range");
            length = reader.len;
            reader.len = end;
        }
        message = _target || new $root.gs_pad_info();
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
                        message.name = value;
                    else
                        delete message.name;
                    continue;
                }
            case 2: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.presence = value;
                    else
                        delete message.presence;
                    continue;
                }
            case 3: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.direction = value;
                    else
                        delete message.direction;
                    continue;
                }
            case 4: {
                    if (wireType !== 2)
                        break;
                    if (!(message.caps && message.caps.length))
                        message.caps = [];
                    message.caps.push($root.gs_capability.decode(reader, reader.uint32(), $undefined, _depth + 1));
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (length !== $undefined) {
            if (reader.pos !== end)
                throw $RangeError("index out of range");
            reader.len = length;
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a gs_pad_info message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_pad_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_pad_info & gs_pad_info.$Shape} gs_pad_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_pad_info.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a gs_pad_info message.
     * @function verify
     * @memberof gs_pad_info
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    gs_pad_info.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.name != null && $Object.hasOwnProperty.call(message, "name"))
            if (!$util.isString(message.name))
                return "name: string expected";
        if (message.presence != null && $Object.hasOwnProperty.call(message, "presence"))
            if (!$util.isString(message.presence))
                return "presence: string expected";
        if (message.direction != null && $Object.hasOwnProperty.call(message, "direction"))
            if (!$util.isString(message.direction))
                return "direction: string expected";
        if (message.caps != null && $Object.hasOwnProperty.call(message, "caps")) {
            if (!$Array.isArray(message.caps))
                return "caps: array expected";
            for (let i = 0; i < message.caps.length; ++i) {
                let error = $root.gs_capability.verify(message.caps[i], _depth + 1);
                if (error)
                    return "caps." + error;
            }
        }
        return null;
    };

    /**
     * Creates a gs_pad_info message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof gs_pad_info
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {gs_pad_info} gs_pad_info
     */
    gs_pad_info.fromObject = function (object, _depth) {
        if (object instanceof $root.gs_pad_info)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".gs_pad_info: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.gs_pad_info();
        if (object.name != null)
            if (typeof object.name !== "string" || object.name.length)
                message.name = $String(object.name);
        if (object.presence != null)
            if (typeof object.presence !== "string" || object.presence.length)
                message.presence = $String(object.presence);
        if (object.direction != null)
            if (typeof object.direction !== "string" || object.direction.length)
                message.direction = $String(object.direction);
        if (object.caps) {
            if (!$Array.isArray(object.caps))
                throw $TypeError(".gs_pad_info.caps: array expected");
            message.caps = $Array(object.caps.length);
            for (let i = 0; i < object.caps.length; ++i) {
                if (!$util.isObject(object.caps[i]))
                    throw $TypeError(".gs_pad_info.caps: object expected");
                message.caps[i] = $root.gs_capability.fromObject(object.caps[i], _depth + 1);
            }
        }
        return message;
    };

    /**
     * Creates a plain object from a gs_pad_info message. Also converts values to other types if specified.
     * @function toObject
     * @memberof gs_pad_info
     * @static
     * @param {gs_pad_info} message gs_pad_info
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    gs_pad_info.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.arrays || options.defaults)
            object.caps = [];
        if (options.defaults) {
            object.name = "";
            object.presence = "";
            object.direction = "";
        }
        if (message.name != null && $Object.hasOwnProperty.call(message, "name"))
            object.name = message.name;
        if (message.presence != null && $Object.hasOwnProperty.call(message, "presence"))
            object.presence = message.presence;
        if (message.direction != null && $Object.hasOwnProperty.call(message, "direction"))
            object.direction = message.direction;
        if (message.caps && message.caps.length) {
            object.caps = $Array(message.caps.length);
            for (let j = 0; j < message.caps.length; ++j)
                object.caps[j] = $root.gs_capability.toObject(message.caps[j], options, _depth + 1);
        }
        return object;
    };

    /**
     * Converts this gs_pad_info to JSON.
     * @function toJSON
     * @memberof gs_pad_info
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    gs_pad_info.prototype.toJSON = function() {
        return gs_pad_info.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for gs_pad_info
     * @function getTypeUrl
     * @memberof gs_pad_info
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    gs_pad_info.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/gs_pad_info";
    };

    return gs_pad_info;
})();

export const gs_element_info = $root.gs_element_info = (() => {

    /**
     * Properties of a gs_element_info.
     * @typedef {Object} gs_element_info.$Properties
     * @property {string|null} [longname] gs_element_info longname
     * @property {string|null} [name] gs_element_info name
     * @property {string|null} ["class"] gs_element_info class
     * @property {string|null} [iconName] gs_element_info iconName
     * @property {string|null} [description] gs_element_info description
     * @property {string|null} [documentationUri] gs_element_info documentationUri
     * @property {Array.<gs_pad_info.$Properties>|null} [inputPads] gs_element_info inputPads
     * @property {Array.<gs_pad_info.$Properties>|null} [outputPads] gs_element_info outputPads
     * @property {Array.<gs_option_info.$Properties>|null} [options] gs_element_info options
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a gs_element_info.
     * @exports Igs_element_info
     * @interface Igs_element_info
     * @augments gs_element_info.$Properties
     * @deprecated Use gs_element_info.$Properties instead.
     */

    /**
     * Shape of a gs_element_info.
     * @typedef {gs_element_info.$Properties} gs_element_info.$Shape
     */

    /**
     * Constructs a new gs_element_info.
     * @exports gs_element_info
     * @classdesc Represents a gs_element_info.
     * @constructor
     * @param {gs_element_info.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const gs_element_info = function (properties) {
        this.inputPads = [];
        this.outputPads = [];
        this.options = [];
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * gs_element_info longname.
     * @member {string} longname
     * @memberof gs_element_info
     * @instance
     */
    gs_element_info.prototype.longname = "";

    /**
     * gs_element_info name.
     * @member {string} name
     * @memberof gs_element_info
     * @instance
     */
    gs_element_info.prototype.name = "";

    /**
     * gs_element_info class.
     * @member {string} class
     * @memberof gs_element_info
     * @instance
     */
    gs_element_info.prototype["class"] = "";

    /**
     * gs_element_info iconName.
     * @member {string} iconName
     * @memberof gs_element_info
     * @instance
     */
    gs_element_info.prototype.iconName = "";

    /**
     * gs_element_info description.
     * @member {string} description
     * @memberof gs_element_info
     * @instance
     */
    gs_element_info.prototype.description = "";

    /**
     * gs_element_info documentationUri.
     * @member {string} documentationUri
     * @memberof gs_element_info
     * @instance
     */
    gs_element_info.prototype.documentationUri = "";

    /**
     * gs_element_info inputPads.
     * @member {Array.<gs_pad_info.$Properties>} inputPads
     * @memberof gs_element_info
     * @instance
     */
    gs_element_info.prototype.inputPads = $util.emptyArray;

    /**
     * gs_element_info outputPads.
     * @member {Array.<gs_pad_info.$Properties>} outputPads
     * @memberof gs_element_info
     * @instance
     */
    gs_element_info.prototype.outputPads = $util.emptyArray;

    /**
     * gs_element_info options.
     * @member {Array.<gs_option_info.$Properties>} options
     * @memberof gs_element_info
     * @instance
     */
    gs_element_info.prototype.options = $util.emptyArray;

    /**
     * Creates a new gs_element_info instance using the specified properties.
     * @function create
     * @memberof gs_element_info
     * @static
     * @param {gs_element_info.$Properties=} [properties] Properties to set
     * @returns {gs_element_info} gs_element_info instance
     * @type {{
     *   (properties: gs_element_info.$Shape): gs_element_info & gs_element_info.$Shape;
     *   (properties?: gs_element_info.$Properties): gs_element_info;
     * }}
     */
    gs_element_info.create = function(properties) {
        return new gs_element_info(properties);
    };

    /**
     * Encodes the specified gs_element_info message. Does not implicitly {@link gs_element_info.verify|verify} messages.
     * @function encode
     * @memberof gs_element_info
     * @static
     * @param {gs_element_info.$Properties} message gs_element_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_element_info.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.longname != null && $Object.hasOwnProperty.call(message, "longname") && message.longname !== "")
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.longname);
        if (message["class"] != null && $Object.hasOwnProperty.call(message, "class") && message["class"] !== "")
            writer.uint32(/* id 2, wireType 2 =*/18).string(message["class"]);
        if (message.iconName != null && $Object.hasOwnProperty.call(message, "iconName") && message.iconName !== "")
            writer.uint32(/* id 3, wireType 2 =*/26).string(message.iconName);
        if (message.description != null && $Object.hasOwnProperty.call(message, "description") && message.description !== "")
            writer.uint32(/* id 4, wireType 2 =*/34).string(message.description);
        if (message.documentationUri != null && $Object.hasOwnProperty.call(message, "documentationUri") && message.documentationUri !== "")
            writer.uint32(/* id 5, wireType 2 =*/42).string(message.documentationUri);
        if (message.name != null && $Object.hasOwnProperty.call(message, "name") && message.name !== "")
            writer.uint32(/* id 6, wireType 2 =*/50).string(message.name);
        if (message.inputPads != null && message.inputPads.length)
            for (let i = 0; i < message.inputPads.length; ++i)
                $root.gs_pad_info.encode(message.inputPads[i], writer.uint32(/* id 7, wireType 2 =*/58).fork(), _depth + 1).ldelim();
        if (message.outputPads != null && message.outputPads.length)
            for (let i = 0; i < message.outputPads.length; ++i)
                $root.gs_pad_info.encode(message.outputPads[i], writer.uint32(/* id 8, wireType 2 =*/66).fork(), _depth + 1).ldelim();
        if (message.options != null && message.options.length)
            for (let i = 0; i < message.options.length; ++i)
                $root.gs_option_info.encode(message.options[i], writer.uint32(/* id 9, wireType 2 =*/74).fork(), _depth + 1).ldelim();
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified gs_element_info message, length delimited. Does not implicitly {@link gs_element_info.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_element_info
     * @static
     * @param {gs_element_info.$Properties} message gs_element_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_element_info.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a gs_element_info message from the specified reader or buffer.
     * @function decode
     * @memberof gs_element_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_element_info & gs_element_info.$Shape} gs_element_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_element_info.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end, message, value;
        if (length === $undefined)
            end = reader.len;
        else {
            end = reader.pos + length;
            if (end > reader.len)
                throw $RangeError("index out of range");
            length = reader.len;
            reader.len = end;
        }
        message = _target || new $root.gs_element_info();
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
                        message.longname = value;
                    else
                        delete message.longname;
                    continue;
                }
            case 6: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.name = value;
                    else
                        delete message.name;
                    continue;
                }
            case 2: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message["class"] = value;
                    else
                        delete message["class"];
                    continue;
                }
            case 3: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.iconName = value;
                    else
                        delete message.iconName;
                    continue;
                }
            case 4: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.description = value;
                    else
                        delete message.description;
                    continue;
                }
            case 5: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.documentationUri = value;
                    else
                        delete message.documentationUri;
                    continue;
                }
            case 7: {
                    if (wireType !== 2)
                        break;
                    if (!(message.inputPads && message.inputPads.length))
                        message.inputPads = [];
                    message.inputPads.push($root.gs_pad_info.decode(reader, reader.uint32(), $undefined, _depth + 1));
                    continue;
                }
            case 8: {
                    if (wireType !== 2)
                        break;
                    if (!(message.outputPads && message.outputPads.length))
                        message.outputPads = [];
                    message.outputPads.push($root.gs_pad_info.decode(reader, reader.uint32(), $undefined, _depth + 1));
                    continue;
                }
            case 9: {
                    if (wireType !== 2)
                        break;
                    if (!(message.options && message.options.length))
                        message.options = [];
                    message.options.push($root.gs_option_info.decode(reader, reader.uint32(), $undefined, _depth + 1));
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (length !== $undefined) {
            if (reader.pos !== end)
                throw $RangeError("index out of range");
            reader.len = length;
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a gs_element_info message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_element_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_element_info & gs_element_info.$Shape} gs_element_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_element_info.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a gs_element_info message.
     * @function verify
     * @memberof gs_element_info
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    gs_element_info.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.longname != null && $Object.hasOwnProperty.call(message, "longname"))
            if (!$util.isString(message.longname))
                return "longname: string expected";
        if (message.name != null && $Object.hasOwnProperty.call(message, "name"))
            if (!$util.isString(message.name))
                return "name: string expected";
        if (message["class"] != null && $Object.hasOwnProperty.call(message, "class"))
            if (!$util.isString(message["class"]))
                return "class: string expected";
        if (message.iconName != null && $Object.hasOwnProperty.call(message, "iconName"))
            if (!$util.isString(message.iconName))
                return "iconName: string expected";
        if (message.description != null && $Object.hasOwnProperty.call(message, "description"))
            if (!$util.isString(message.description))
                return "description: string expected";
        if (message.documentationUri != null && $Object.hasOwnProperty.call(message, "documentationUri"))
            if (!$util.isString(message.documentationUri))
                return "documentationUri: string expected";
        if (message.inputPads != null && $Object.hasOwnProperty.call(message, "inputPads")) {
            if (!$Array.isArray(message.inputPads))
                return "inputPads: array expected";
            for (let i = 0; i < message.inputPads.length; ++i) {
                let error = $root.gs_pad_info.verify(message.inputPads[i], _depth + 1);
                if (error)
                    return "inputPads." + error;
            }
        }
        if (message.outputPads != null && $Object.hasOwnProperty.call(message, "outputPads")) {
            if (!$Array.isArray(message.outputPads))
                return "outputPads: array expected";
            for (let i = 0; i < message.outputPads.length; ++i) {
                let error = $root.gs_pad_info.verify(message.outputPads[i], _depth + 1);
                if (error)
                    return "outputPads." + error;
            }
        }
        if (message.options != null && $Object.hasOwnProperty.call(message, "options")) {
            if (!$Array.isArray(message.options))
                return "options: array expected";
            for (let i = 0; i < message.options.length; ++i) {
                let error = $root.gs_option_info.verify(message.options[i], _depth + 1);
                if (error)
                    return "options." + error;
            }
        }
        return null;
    };

    /**
     * Creates a gs_element_info message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof gs_element_info
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {gs_element_info} gs_element_info
     */
    gs_element_info.fromObject = function (object, _depth) {
        if (object instanceof $root.gs_element_info)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".gs_element_info: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.gs_element_info();
        if (object.longname != null)
            if (typeof object.longname !== "string" || object.longname.length)
                message.longname = $String(object.longname);
        if (object.name != null)
            if (typeof object.name !== "string" || object.name.length)
                message.name = $String(object.name);
        if (object["class"] != null)
            if (typeof object["class"] !== "string" || object["class"].length)
                message["class"] = $String(object["class"]);
        if (object.iconName != null)
            if (typeof object.iconName !== "string" || object.iconName.length)
                message.iconName = $String(object.iconName);
        if (object.description != null)
            if (typeof object.description !== "string" || object.description.length)
                message.description = $String(object.description);
        if (object.documentationUri != null)
            if (typeof object.documentationUri !== "string" || object.documentationUri.length)
                message.documentationUri = $String(object.documentationUri);
        if (object.inputPads) {
            if (!$Array.isArray(object.inputPads))
                throw $TypeError(".gs_element_info.inputPads: array expected");
            message.inputPads = $Array(object.inputPads.length);
            for (let i = 0; i < object.inputPads.length; ++i) {
                if (!$util.isObject(object.inputPads[i]))
                    throw $TypeError(".gs_element_info.inputPads: object expected");
                message.inputPads[i] = $root.gs_pad_info.fromObject(object.inputPads[i], _depth + 1);
            }
        }
        if (object.outputPads) {
            if (!$Array.isArray(object.outputPads))
                throw $TypeError(".gs_element_info.outputPads: array expected");
            message.outputPads = $Array(object.outputPads.length);
            for (let i = 0; i < object.outputPads.length; ++i) {
                if (!$util.isObject(object.outputPads[i]))
                    throw $TypeError(".gs_element_info.outputPads: object expected");
                message.outputPads[i] = $root.gs_pad_info.fromObject(object.outputPads[i], _depth + 1);
            }
        }
        if (object.options) {
            if (!$Array.isArray(object.options))
                throw $TypeError(".gs_element_info.options: array expected");
            message.options = $Array(object.options.length);
            for (let i = 0; i < object.options.length; ++i) {
                if (!$util.isObject(object.options[i]))
                    throw $TypeError(".gs_element_info.options: object expected");
                message.options[i] = $root.gs_option_info.fromObject(object.options[i], _depth + 1);
            }
        }
        return message;
    };

    /**
     * Creates a plain object from a gs_element_info message. Also converts values to other types if specified.
     * @function toObject
     * @memberof gs_element_info
     * @static
     * @param {gs_element_info} message gs_element_info
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    gs_element_info.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.arrays || options.defaults) {
            object.inputPads = [];
            object.outputPads = [];
            object.options = [];
        }
        if (options.defaults) {
            object.longname = "";
            object["class"] = "";
            object.iconName = "";
            object.description = "";
            object.documentationUri = "";
            object.name = "";
        }
        if (message.longname != null && $Object.hasOwnProperty.call(message, "longname"))
            object.longname = message.longname;
        if (message["class"] != null && $Object.hasOwnProperty.call(message, "class"))
            object["class"] = message["class"];
        if (message.iconName != null && $Object.hasOwnProperty.call(message, "iconName"))
            object.iconName = message.iconName;
        if (message.description != null && $Object.hasOwnProperty.call(message, "description"))
            object.description = message.description;
        if (message.documentationUri != null && $Object.hasOwnProperty.call(message, "documentationUri"))
            object.documentationUri = message.documentationUri;
        if (message.name != null && $Object.hasOwnProperty.call(message, "name"))
            object.name = message.name;
        if (message.inputPads && message.inputPads.length) {
            object.inputPads = $Array(message.inputPads.length);
            for (let j = 0; j < message.inputPads.length; ++j)
                object.inputPads[j] = $root.gs_pad_info.toObject(message.inputPads[j], options, _depth + 1);
        }
        if (message.outputPads && message.outputPads.length) {
            object.outputPads = $Array(message.outputPads.length);
            for (let j = 0; j < message.outputPads.length; ++j)
                object.outputPads[j] = $root.gs_pad_info.toObject(message.outputPads[j], options, _depth + 1);
        }
        if (message.options && message.options.length) {
            object.options = $Array(message.options.length);
            for (let j = 0; j < message.options.length; ++j)
                object.options[j] = $root.gs_option_info.toObject(message.options[j], options, _depth + 1);
        }
        return object;
    };

    /**
     * Converts this gs_element_info to JSON.
     * @function toJSON
     * @memberof gs_element_info
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    gs_element_info.prototype.toJSON = function() {
        return gs_element_info.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for gs_element_info
     * @function getTypeUrl
     * @memberof gs_element_info
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    gs_element_info.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/gs_element_info";
    };

    return gs_element_info;
})();

export const gs_option_info = $root.gs_option_info = (() => {

    /**
     * Properties of a gs_option_info.
     * @typedef {Object} gs_option_info.$Properties
     * @property {string|null} [name] gs_option_info name
     * @property {string|null} [nick] gs_option_info nick
     * @property {string|null} [blurb] gs_option_info blurb
     * @property {string|null} [typeName] gs_option_info typeName
     * @property {string|null} [defaultValue] gs_option_info defaultValue
     * @property {Array.<string>|null} [enumValues] gs_option_info enumValues
     * @property {number|Long|null} [intMin] gs_option_info intMin
     * @property {number|Long|null} [intMax] gs_option_info intMax
     * @property {number|null} [doubleMin] gs_option_info doubleMin
     * @property {number|null} [doubleMax] gs_option_info doubleMax
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a gs_option_info.
     * @exports Igs_option_info
     * @interface Igs_option_info
     * @augments gs_option_info.$Properties
     * @deprecated Use gs_option_info.$Properties instead.
     */

    /**
     * Shape of a gs_option_info.
     * @typedef {gs_option_info.$Properties} gs_option_info.$Shape
     */

    /**
     * Constructs a new gs_option_info.
     * @exports gs_option_info
     * @classdesc Represents a gs_option_info.
     * @constructor
     * @param {gs_option_info.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const gs_option_info = function (properties) {
        this.enumValues = [];
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * gs_option_info name.
     * @member {string} name
     * @memberof gs_option_info
     * @instance
     */
    gs_option_info.prototype.name = "";

    /**
     * gs_option_info nick.
     * @member {string} nick
     * @memberof gs_option_info
     * @instance
     */
    gs_option_info.prototype.nick = "";

    /**
     * gs_option_info blurb.
     * @member {string} blurb
     * @memberof gs_option_info
     * @instance
     */
    gs_option_info.prototype.blurb = "";

    /**
     * gs_option_info typeName.
     * @member {string} typeName
     * @memberof gs_option_info
     * @instance
     */
    gs_option_info.prototype.typeName = "";

    /**
     * gs_option_info defaultValue.
     * @member {string} defaultValue
     * @memberof gs_option_info
     * @instance
     */
    gs_option_info.prototype.defaultValue = "";

    /**
     * gs_option_info enumValues.
     * @member {Array.<string>} enumValues
     * @memberof gs_option_info
     * @instance
     */
    gs_option_info.prototype.enumValues = $util.emptyArray;

    /**
     * gs_option_info intMin.
     * @member {number|Long} intMin
     * @memberof gs_option_info
     * @instance
     */
    gs_option_info.prototype.intMin = $util.Long ? $util.Long.fromBits(0,0,false) : 0;

    /**
     * gs_option_info intMax.
     * @member {number|Long} intMax
     * @memberof gs_option_info
     * @instance
     */
    gs_option_info.prototype.intMax = $util.Long ? $util.Long.fromBits(0,0,false) : 0;

    /**
     * gs_option_info doubleMin.
     * @member {number} doubleMin
     * @memberof gs_option_info
     * @instance
     */
    gs_option_info.prototype.doubleMin = 0;

    /**
     * gs_option_info doubleMax.
     * @member {number} doubleMax
     * @memberof gs_option_info
     * @instance
     */
    gs_option_info.prototype.doubleMax = 0;

    /**
     * Creates a new gs_option_info instance using the specified properties.
     * @function create
     * @memberof gs_option_info
     * @static
     * @param {gs_option_info.$Properties=} [properties] Properties to set
     * @returns {gs_option_info} gs_option_info instance
     * @type {{
     *   (properties: gs_option_info.$Shape): gs_option_info & gs_option_info.$Shape;
     *   (properties?: gs_option_info.$Properties): gs_option_info;
     * }}
     */
    gs_option_info.create = function(properties) {
        return new gs_option_info(properties);
    };

    /**
     * Encodes the specified gs_option_info message. Does not implicitly {@link gs_option_info.verify|verify} messages.
     * @function encode
     * @memberof gs_option_info
     * @static
     * @param {gs_option_info.$Properties} message gs_option_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_option_info.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.name != null && $Object.hasOwnProperty.call(message, "name") && message.name !== "")
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.name);
        if (message.nick != null && $Object.hasOwnProperty.call(message, "nick") && message.nick !== "")
            writer.uint32(/* id 2, wireType 2 =*/18).string(message.nick);
        if (message.blurb != null && $Object.hasOwnProperty.call(message, "blurb") && message.blurb !== "")
            writer.uint32(/* id 3, wireType 2 =*/26).string(message.blurb);
        if (message.typeName != null && $Object.hasOwnProperty.call(message, "typeName") && message.typeName !== "")
            writer.uint32(/* id 4, wireType 2 =*/34).string(message.typeName);
        if (message.defaultValue != null && $Object.hasOwnProperty.call(message, "defaultValue") && message.defaultValue !== "")
            writer.uint32(/* id 5, wireType 2 =*/42).string(message.defaultValue);
        if (message.enumValues != null && message.enumValues.length)
            for (let i = 0; i < message.enumValues.length; ++i)
                writer.uint32(/* id 6, wireType 2 =*/50).string(message.enumValues[i]);
        if (message.intMin != null && $Object.hasOwnProperty.call(message, "intMin") && (typeof message.intMin === "object" ? message.intMin.low || message.intMin.high : message.intMin !== 0))
            writer.uint32(/* id 7, wireType 0 =*/56).sint64(message.intMin);
        if (message.intMax != null && $Object.hasOwnProperty.call(message, "intMax") && (typeof message.intMax === "object" ? message.intMax.low || message.intMax.high : message.intMax !== 0))
            writer.uint32(/* id 8, wireType 0 =*/64).sint64(message.intMax);
        if (message.doubleMin != null && $Object.hasOwnProperty.call(message, "doubleMin") && !$Object.is(message.doubleMin, 0))
            writer.uint32(/* id 9, wireType 1 =*/73).double(message.doubleMin);
        if (message.doubleMax != null && $Object.hasOwnProperty.call(message, "doubleMax") && !$Object.is(message.doubleMax, 0))
            writer.uint32(/* id 10, wireType 1 =*/81).double(message.doubleMax);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified gs_option_info message, length delimited. Does not implicitly {@link gs_option_info.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_option_info
     * @static
     * @param {gs_option_info.$Properties} message gs_option_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_option_info.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a gs_option_info message from the specified reader or buffer.
     * @function decode
     * @memberof gs_option_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_option_info & gs_option_info.$Shape} gs_option_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_option_info.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end, message, value;
        if (length === $undefined)
            end = reader.len;
        else {
            end = reader.pos + length;
            if (end > reader.len)
                throw $RangeError("index out of range");
            length = reader.len;
            reader.len = end;
        }
        message = _target || new $root.gs_option_info();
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
                        message.name = value;
                    else
                        delete message.name;
                    continue;
                }
            case 2: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.nick = value;
                    else
                        delete message.nick;
                    continue;
                }
            case 3: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.blurb = value;
                    else
                        delete message.blurb;
                    continue;
                }
            case 4: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.typeName = value;
                    else
                        delete message.typeName;
                    continue;
                }
            case 5: {
                    if (wireType !== 2)
                        break;
                    if ((value = reader.stringVerify()).length)
                        message.defaultValue = value;
                    else
                        delete message.defaultValue;
                    continue;
                }
            case 6: {
                    if (wireType !== 2)
                        break;
                    if (!(message.enumValues && message.enumValues.length))
                        message.enumValues = [];
                    message.enumValues.push(reader.stringVerify());
                    continue;
                }
            case 7: {
                    if (wireType !== 0)
                        break;
                    if (typeof (value = reader.sint64()) === "object" ? value.low || value.high : value !== 0)
                        message.intMin = value;
                    else
                        delete message.intMin;
                    continue;
                }
            case 8: {
                    if (wireType !== 0)
                        break;
                    if (typeof (value = reader.sint64()) === "object" ? value.low || value.high : value !== 0)
                        message.intMax = value;
                    else
                        delete message.intMax;
                    continue;
                }
            case 9: {
                    if (wireType !== 1)
                        break;
                    if (!$Object.is(value = reader.double(), 0))
                        message.doubleMin = value;
                    else
                        delete message.doubleMin;
                    continue;
                }
            case 10: {
                    if (wireType !== 1)
                        break;
                    if (!$Object.is(value = reader.double(), 0))
                        message.doubleMax = value;
                    else
                        delete message.doubleMax;
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (length !== $undefined) {
            if (reader.pos !== end)
                throw $RangeError("index out of range");
            reader.len = length;
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a gs_option_info message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_option_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_option_info & gs_option_info.$Shape} gs_option_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_option_info.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a gs_option_info message.
     * @function verify
     * @memberof gs_option_info
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    gs_option_info.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.name != null && $Object.hasOwnProperty.call(message, "name"))
            if (!$util.isString(message.name))
                return "name: string expected";
        if (message.nick != null && $Object.hasOwnProperty.call(message, "nick"))
            if (!$util.isString(message.nick))
                return "nick: string expected";
        if (message.blurb != null && $Object.hasOwnProperty.call(message, "blurb"))
            if (!$util.isString(message.blurb))
                return "blurb: string expected";
        if (message.typeName != null && $Object.hasOwnProperty.call(message, "typeName"))
            if (!$util.isString(message.typeName))
                return "typeName: string expected";
        if (message.defaultValue != null && $Object.hasOwnProperty.call(message, "defaultValue"))
            if (!$util.isString(message.defaultValue))
                return "defaultValue: string expected";
        if (message.enumValues != null && $Object.hasOwnProperty.call(message, "enumValues")) {
            if (!$Array.isArray(message.enumValues))
                return "enumValues: array expected";
            for (let i = 0; i < message.enumValues.length; ++i)
                if (!$util.isString(message.enumValues[i]))
                    return "enumValues: string[] expected";
        }
        if (message.intMin != null && $Object.hasOwnProperty.call(message, "intMin"))
            if (!$util.isInteger(message.intMin) && !(message.intMin && $util.isInteger(message.intMin.low) && $util.isInteger(message.intMin.high)))
                return "intMin: integer|Long expected";
        if (message.intMax != null && $Object.hasOwnProperty.call(message, "intMax"))
            if (!$util.isInteger(message.intMax) && !(message.intMax && $util.isInteger(message.intMax.low) && $util.isInteger(message.intMax.high)))
                return "intMax: integer|Long expected";
        if (message.doubleMin != null && $Object.hasOwnProperty.call(message, "doubleMin"))
            if (typeof message.doubleMin !== "number")
                return "doubleMin: number expected";
        if (message.doubleMax != null && $Object.hasOwnProperty.call(message, "doubleMax"))
            if (typeof message.doubleMax !== "number")
                return "doubleMax: number expected";
        return null;
    };

    /**
     * Creates a gs_option_info message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof gs_option_info
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {gs_option_info} gs_option_info
     */
    gs_option_info.fromObject = function (object, _depth) {
        if (object instanceof $root.gs_option_info)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".gs_option_info: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.gs_option_info();
        if (object.name != null)
            if (typeof object.name !== "string" || object.name.length)
                message.name = $String(object.name);
        if (object.nick != null)
            if (typeof object.nick !== "string" || object.nick.length)
                message.nick = $String(object.nick);
        if (object.blurb != null)
            if (typeof object.blurb !== "string" || object.blurb.length)
                message.blurb = $String(object.blurb);
        if (object.typeName != null)
            if (typeof object.typeName !== "string" || object.typeName.length)
                message.typeName = $String(object.typeName);
        if (object.defaultValue != null)
            if (typeof object.defaultValue !== "string" || object.defaultValue.length)
                message.defaultValue = $String(object.defaultValue);
        if (object.enumValues) {
            if (!$Array.isArray(object.enumValues))
                throw $TypeError(".gs_option_info.enumValues: array expected");
            message.enumValues = $Array(object.enumValues.length);
            for (let i = 0; i < object.enumValues.length; ++i)
                message.enumValues[i] = $String(object.enumValues[i]);
        }
        if (object.intMin != null)
            if (typeof object.intMin === "object" ? object.intMin.low || object.intMin.high : $Number(object.intMin) !== 0)
                if ($util.Long)
                    message.intMin = $util.Long.fromValue(object.intMin, false);
                else if (typeof object.intMin === "string")
                    message.intMin = $parseInt(object.intMin, 10);
                else if (typeof object.intMin === "number")
                    message.intMin = object.intMin;
                else if (typeof object.intMin === "object")
                    message.intMin = new $util.LongBits(object.intMin.low >>> 0, object.intMin.high >>> 0).toNumber();
        if (object.intMax != null)
            if (typeof object.intMax === "object" ? object.intMax.low || object.intMax.high : $Number(object.intMax) !== 0)
                if ($util.Long)
                    message.intMax = $util.Long.fromValue(object.intMax, false);
                else if (typeof object.intMax === "string")
                    message.intMax = $parseInt(object.intMax, 10);
                else if (typeof object.intMax === "number")
                    message.intMax = object.intMax;
                else if (typeof object.intMax === "object")
                    message.intMax = new $util.LongBits(object.intMax.low >>> 0, object.intMax.high >>> 0).toNumber();
        if (object.doubleMin != null)
            if (!$Object.is($Number(object.doubleMin), 0))
                message.doubleMin = $Number(object.doubleMin);
        if (object.doubleMax != null)
            if (!$Object.is($Number(object.doubleMax), 0))
                message.doubleMax = $Number(object.doubleMax);
        return message;
    };

    /**
     * Creates a plain object from a gs_option_info message. Also converts values to other types if specified.
     * @function toObject
     * @memberof gs_option_info
     * @static
     * @param {gs_option_info} message gs_option_info
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    gs_option_info.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.arrays || options.defaults)
            object.enumValues = [];
        if (options.defaults) {
            object.name = "";
            object.nick = "";
            object.blurb = "";
            object.typeName = "";
            object.defaultValue = "";
            if ($util.Long) {
                let long = new $util.Long(0, 0, false);
                object.intMin = options.longs === $String ? long.toString() : options.longs === $Number ? long.toNumber() : typeof $BigInt !== "undefined" && options.longs === $BigInt ? long.toBigInt() : long;
            } else
                object.intMin = options.longs === $String ? "0" : typeof $BigInt !== "undefined" && options.longs === $BigInt ? $BigInt("0") : 0;
            if ($util.Long) {
                let long = new $util.Long(0, 0, false);
                object.intMax = options.longs === $String ? long.toString() : options.longs === $Number ? long.toNumber() : typeof $BigInt !== "undefined" && options.longs === $BigInt ? long.toBigInt() : long;
            } else
                object.intMax = options.longs === $String ? "0" : typeof $BigInt !== "undefined" && options.longs === $BigInt ? $BigInt("0") : 0;
            object.doubleMin = 0;
            object.doubleMax = 0;
        }
        if (message.name != null && $Object.hasOwnProperty.call(message, "name"))
            object.name = message.name;
        if (message.nick != null && $Object.hasOwnProperty.call(message, "nick"))
            object.nick = message.nick;
        if (message.blurb != null && $Object.hasOwnProperty.call(message, "blurb"))
            object.blurb = message.blurb;
        if (message.typeName != null && $Object.hasOwnProperty.call(message, "typeName"))
            object.typeName = message.typeName;
        if (message.defaultValue != null && $Object.hasOwnProperty.call(message, "defaultValue"))
            object.defaultValue = message.defaultValue;
        if (message.enumValues && message.enumValues.length) {
            object.enumValues = $Array(message.enumValues.length);
            for (let j = 0; j < message.enumValues.length; ++j)
                object.enumValues[j] = message.enumValues[j];
        }
        if (message.intMin != null && $Object.hasOwnProperty.call(message, "intMin"))
            if (typeof $BigInt !== "undefined" && options.longs === $BigInt)
                object.intMin = typeof message.intMin === "number" ? $BigInt(message.intMin) : $util.Long.fromBits(message.intMin.low >>> 0, message.intMin.high >>> 0, false).toBigInt();
            else if (typeof message.intMin === "number")
                object.intMin = options.longs === $String ? $String(message.intMin) : message.intMin;
            else
                object.intMin = options.longs === $String ? $util.Long.prototype.toString.call(message.intMin) : options.longs === $Number ? new $util.LongBits(message.intMin.low >>> 0, message.intMin.high >>> 0).toNumber() : message.intMin;
        if (message.intMax != null && $Object.hasOwnProperty.call(message, "intMax"))
            if (typeof $BigInt !== "undefined" && options.longs === $BigInt)
                object.intMax = typeof message.intMax === "number" ? $BigInt(message.intMax) : $util.Long.fromBits(message.intMax.low >>> 0, message.intMax.high >>> 0, false).toBigInt();
            else if (typeof message.intMax === "number")
                object.intMax = options.longs === $String ? $String(message.intMax) : message.intMax;
            else
                object.intMax = options.longs === $String ? $util.Long.prototype.toString.call(message.intMax) : options.longs === $Number ? new $util.LongBits(message.intMax.low >>> 0, message.intMax.high >>> 0).toNumber() : message.intMax;
        if (message.doubleMin != null && $Object.hasOwnProperty.call(message, "doubleMin"))
            object.doubleMin = options.json && !$isFinite(message.doubleMin) ? $String(message.doubleMin) : message.doubleMin;
        if (message.doubleMax != null && $Object.hasOwnProperty.call(message, "doubleMax"))
            object.doubleMax = options.json && !$isFinite(message.doubleMax) ? $String(message.doubleMax) : message.doubleMax;
        return object;
    };

    /**
     * Converts this gs_option_info to JSON.
     * @function toJSON
     * @memberof gs_option_info
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    gs_option_info.prototype.toJSON = function() {
        return gs_option_info.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for gs_option_info
     * @function getTypeUrl
     * @memberof gs_option_info
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    gs_option_info.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/gs_option_info";
    };

    return gs_option_info;
})();

export const gs_elements_info = $root.gs_elements_info = (() => {

    /**
     * Properties of a gs_elements_info.
     * @typedef {Object} gs_elements_info.$Properties
     * @property {Array.<gs_element_info.$Properties>|null} [elements] gs_elements_info elements
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a gs_elements_info.
     * @exports Igs_elements_info
     * @interface Igs_elements_info
     * @augments gs_elements_info.$Properties
     * @deprecated Use gs_elements_info.$Properties instead.
     */

    /**
     * Shape of a gs_elements_info.
     * @typedef {gs_elements_info.$Properties} gs_elements_info.$Shape
     */

    /**
     * Constructs a new gs_elements_info.
     * @exports gs_elements_info
     * @classdesc Represents a gs_elements_info.
     * @constructor
     * @param {gs_elements_info.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const gs_elements_info = function (properties) {
        this.elements = [];
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * gs_elements_info elements.
     * @member {Array.<gs_element_info.$Properties>} elements
     * @memberof gs_elements_info
     * @instance
     */
    gs_elements_info.prototype.elements = $util.emptyArray;

    /**
     * Creates a new gs_elements_info instance using the specified properties.
     * @function create
     * @memberof gs_elements_info
     * @static
     * @param {gs_elements_info.$Properties=} [properties] Properties to set
     * @returns {gs_elements_info} gs_elements_info instance
     * @type {{
     *   (properties: gs_elements_info.$Shape): gs_elements_info & gs_elements_info.$Shape;
     *   (properties?: gs_elements_info.$Properties): gs_elements_info;
     * }}
     */
    gs_elements_info.create = function(properties) {
        return new gs_elements_info(properties);
    };

    /**
     * Encodes the specified gs_elements_info message. Does not implicitly {@link gs_elements_info.verify|verify} messages.
     * @function encode
     * @memberof gs_elements_info
     * @static
     * @param {gs_elements_info.$Properties} message gs_elements_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_elements_info.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.elements != null && message.elements.length)
            for (let i = 0; i < message.elements.length; ++i)
                $root.gs_element_info.encode(message.elements[i], writer.uint32(/* id 1, wireType 2 =*/10).fork(), _depth + 1).ldelim();
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified gs_elements_info message, length delimited. Does not implicitly {@link gs_elements_info.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_elements_info
     * @static
     * @param {gs_elements_info.$Properties} message gs_elements_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_elements_info.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a gs_elements_info message from the specified reader or buffer.
     * @function decode
     * @memberof gs_elements_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_elements_info & gs_elements_info.$Shape} gs_elements_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_elements_info.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end, message;
        if (length === $undefined)
            end = reader.len;
        else {
            end = reader.pos + length;
            if (end > reader.len)
                throw $RangeError("index out of range");
            length = reader.len;
            reader.len = end;
        }
        message = _target || new $root.gs_elements_info();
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
                    if (!(message.elements && message.elements.length))
                        message.elements = [];
                    message.elements.push($root.gs_element_info.decode(reader, reader.uint32(), $undefined, _depth + 1));
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (length !== $undefined) {
            if (reader.pos !== end)
                throw $RangeError("index out of range");
            reader.len = length;
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a gs_elements_info message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_elements_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_elements_info & gs_elements_info.$Shape} gs_elements_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_elements_info.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a gs_elements_info message.
     * @function verify
     * @memberof gs_elements_info
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    gs_elements_info.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.elements != null && $Object.hasOwnProperty.call(message, "elements")) {
            if (!$Array.isArray(message.elements))
                return "elements: array expected";
            for (let i = 0; i < message.elements.length; ++i) {
                let error = $root.gs_element_info.verify(message.elements[i], _depth + 1);
                if (error)
                    return "elements." + error;
            }
        }
        return null;
    };

    /**
     * Creates a gs_elements_info message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof gs_elements_info
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {gs_elements_info} gs_elements_info
     */
    gs_elements_info.fromObject = function (object, _depth) {
        if (object instanceof $root.gs_elements_info)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".gs_elements_info: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.gs_elements_info();
        if (object.elements) {
            if (!$Array.isArray(object.elements))
                throw $TypeError(".gs_elements_info.elements: array expected");
            message.elements = $Array(object.elements.length);
            for (let i = 0; i < object.elements.length; ++i) {
                if (!$util.isObject(object.elements[i]))
                    throw $TypeError(".gs_elements_info.elements: object expected");
                message.elements[i] = $root.gs_element_info.fromObject(object.elements[i], _depth + 1);
            }
        }
        return message;
    };

    /**
     * Creates a plain object from a gs_elements_info message. Also converts values to other types if specified.
     * @function toObject
     * @memberof gs_elements_info
     * @static
     * @param {gs_elements_info} message gs_elements_info
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    gs_elements_info.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.arrays || options.defaults)
            object.elements = [];
        if (message.elements && message.elements.length) {
            object.elements = $Array(message.elements.length);
            for (let j = 0; j < message.elements.length; ++j)
                object.elements[j] = $root.gs_element_info.toObject(message.elements[j], options, _depth + 1);
        }
        return object;
    };

    /**
     * Converts this gs_elements_info to JSON.
     * @function toJSON
     * @memberof gs_elements_info
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    gs_elements_info.prototype.toJSON = function() {
        return gs_elements_info.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for gs_elements_info
     * @function getTypeUrl
     * @memberof gs_elements_info
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    gs_elements_info.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/gs_elements_info";
    };

    return gs_elements_info;
})();

export const gs_run_pipeline_request = $root.gs_run_pipeline_request = (() => {

    /**
     * Properties of a gs_run_pipeline_request.
     * @typedef {Object} gs_run_pipeline_request.$Properties
     * @property {string|null} [pipeline] gs_run_pipeline_request pipeline
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a gs_run_pipeline_request.
     * @exports Igs_run_pipeline_request
     * @interface Igs_run_pipeline_request
     * @augments gs_run_pipeline_request.$Properties
     * @deprecated Use gs_run_pipeline_request.$Properties instead.
     */

    /**
     * Shape of a gs_run_pipeline_request.
     * @typedef {gs_run_pipeline_request.$Properties} gs_run_pipeline_request.$Shape
     */

    /**
     * Constructs a new gs_run_pipeline_request.
     * @exports gs_run_pipeline_request
     * @classdesc Represents a gs_run_pipeline_request.
     * @constructor
     * @param {gs_run_pipeline_request.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const gs_run_pipeline_request = function (properties) {
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * gs_run_pipeline_request pipeline.
     * @member {string} pipeline
     * @memberof gs_run_pipeline_request
     * @instance
     */
    gs_run_pipeline_request.prototype.pipeline = "";

    /**
     * Creates a new gs_run_pipeline_request instance using the specified properties.
     * @function create
     * @memberof gs_run_pipeline_request
     * @static
     * @param {gs_run_pipeline_request.$Properties=} [properties] Properties to set
     * @returns {gs_run_pipeline_request} gs_run_pipeline_request instance
     * @type {{
     *   (properties: gs_run_pipeline_request.$Shape): gs_run_pipeline_request & gs_run_pipeline_request.$Shape;
     *   (properties?: gs_run_pipeline_request.$Properties): gs_run_pipeline_request;
     * }}
     */
    gs_run_pipeline_request.create = function(properties) {
        return new gs_run_pipeline_request(properties);
    };

    /**
     * Encodes the specified gs_run_pipeline_request message. Does not implicitly {@link gs_run_pipeline_request.verify|verify} messages.
     * @function encode
     * @memberof gs_run_pipeline_request
     * @static
     * @param {gs_run_pipeline_request.$Properties} message gs_run_pipeline_request message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_run_pipeline_request.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.pipeline != null && $Object.hasOwnProperty.call(message, "pipeline") && message.pipeline !== "")
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.pipeline);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified gs_run_pipeline_request message, length delimited. Does not implicitly {@link gs_run_pipeline_request.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_run_pipeline_request
     * @static
     * @param {gs_run_pipeline_request.$Properties} message gs_run_pipeline_request message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_run_pipeline_request.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a gs_run_pipeline_request message from the specified reader or buffer.
     * @function decode
     * @memberof gs_run_pipeline_request
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_run_pipeline_request & gs_run_pipeline_request.$Shape} gs_run_pipeline_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_run_pipeline_request.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end, message, value;
        if (length === $undefined)
            end = reader.len;
        else {
            end = reader.pos + length;
            if (end > reader.len)
                throw $RangeError("index out of range");
            length = reader.len;
            reader.len = end;
        }
        message = _target || new $root.gs_run_pipeline_request();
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
                        message.pipeline = value;
                    else
                        delete message.pipeline;
                    continue;
                }
            }
            reader.skipType(wireType, _depth, tag);
            if (!reader.discardUnknown) {
                $util.makeProp(message, "$unknowns", false);
                (message.$unknowns || (message.$unknowns = [])).push(reader.raw(start, reader.pos));
            }
        }
        if (length !== $undefined) {
            if (reader.pos !== end)
                throw $RangeError("index out of range");
            reader.len = length;
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a gs_run_pipeline_request message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_run_pipeline_request
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_run_pipeline_request & gs_run_pipeline_request.$Shape} gs_run_pipeline_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_run_pipeline_request.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a gs_run_pipeline_request message.
     * @function verify
     * @memberof gs_run_pipeline_request
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    gs_run_pipeline_request.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.pipeline != null && $Object.hasOwnProperty.call(message, "pipeline"))
            if (!$util.isString(message.pipeline))
                return "pipeline: string expected";
        return null;
    };

    /**
     * Creates a gs_run_pipeline_request message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof gs_run_pipeline_request
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {gs_run_pipeline_request} gs_run_pipeline_request
     */
    gs_run_pipeline_request.fromObject = function (object, _depth) {
        if (object instanceof $root.gs_run_pipeline_request)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".gs_run_pipeline_request: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.gs_run_pipeline_request();
        if (object.pipeline != null)
            if (typeof object.pipeline !== "string" || object.pipeline.length)
                message.pipeline = $String(object.pipeline);
        return message;
    };

    /**
     * Creates a plain object from a gs_run_pipeline_request message. Also converts values to other types if specified.
     * @function toObject
     * @memberof gs_run_pipeline_request
     * @static
     * @param {gs_run_pipeline_request} message gs_run_pipeline_request
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    gs_run_pipeline_request.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.defaults)
            object.pipeline = "";
        if (message.pipeline != null && $Object.hasOwnProperty.call(message, "pipeline"))
            object.pipeline = message.pipeline;
        return object;
    };

    /**
     * Converts this gs_run_pipeline_request to JSON.
     * @function toJSON
     * @memberof gs_run_pipeline_request
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    gs_run_pipeline_request.prototype.toJSON = function() {
        return gs_run_pipeline_request.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for gs_run_pipeline_request
     * @function getTypeUrl
     * @memberof gs_run_pipeline_request
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    gs_run_pipeline_request.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/gs_run_pipeline_request";
    };

    return gs_run_pipeline_request;
})();

export const gs_pipeline_output = $root.gs_pipeline_output = (() => {

    /**
     * Properties of a gs_pipeline_output.
     * @typedef {Object} gs_pipeline_output.$Properties
     * @property {string|null} [output] gs_pipeline_output output
     * @property {number|null} [exitCode] gs_pipeline_output exitCode
     * @property {string|null} [error] gs_pipeline_output error
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */

    /**
     * Properties of a gs_pipeline_output.
     * @exports Igs_pipeline_output
     * @interface Igs_pipeline_output
     * @augments gs_pipeline_output.$Properties
     * @deprecated Use gs_pipeline_output.$Properties instead.
     */

    /**
     * Shape of a gs_pipeline_output.
     * @typedef {gs_pipeline_output.$Properties} gs_pipeline_output.$Shape
     */

    /**
     * Constructs a new gs_pipeline_output.
     * @exports gs_pipeline_output
     * @classdesc Represents a gs_pipeline_output.
     * @constructor
     * @param {gs_pipeline_output.$Properties=} [properties] Properties to set
     * @property {Array.<Uint8Array>} [$unknowns] Unknown fields preserved while decoding when enabled
     */
    const gs_pipeline_output = function (properties) {
        if (properties)
            for (let keys = $Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null && keys[i] !== "__proto__")
                    this[keys[i]] = properties[keys[i]];
    };

    /**
     * gs_pipeline_output output.
     * @member {string} output
     * @memberof gs_pipeline_output
     * @instance
     */
    gs_pipeline_output.prototype.output = "";

    /**
     * gs_pipeline_output exitCode.
     * @member {number} exitCode
     * @memberof gs_pipeline_output
     * @instance
     */
    gs_pipeline_output.prototype.exitCode = 0;

    /**
     * gs_pipeline_output error.
     * @member {string} error
     * @memberof gs_pipeline_output
     * @instance
     */
    gs_pipeline_output.prototype.error = "";

    /**
     * Creates a new gs_pipeline_output instance using the specified properties.
     * @function create
     * @memberof gs_pipeline_output
     * @static
     * @param {gs_pipeline_output.$Properties=} [properties] Properties to set
     * @returns {gs_pipeline_output} gs_pipeline_output instance
     * @type {{
     *   (properties: gs_pipeline_output.$Shape): gs_pipeline_output & gs_pipeline_output.$Shape;
     *   (properties?: gs_pipeline_output.$Properties): gs_pipeline_output;
     * }}
     */
    gs_pipeline_output.create = function(properties) {
        return new gs_pipeline_output(properties);
    };

    /**
     * Encodes the specified gs_pipeline_output message. Does not implicitly {@link gs_pipeline_output.verify|verify} messages.
     * @function encode
     * @memberof gs_pipeline_output
     * @static
     * @param {gs_pipeline_output.$Properties} message gs_pipeline_output message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_pipeline_output.encode = function (message, writer, _depth) {
        if (!writer)
            writer = $Writer.create();
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        if (message.output != null && $Object.hasOwnProperty.call(message, "output") && message.output !== "")
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.output);
        if (message.exitCode != null && $Object.hasOwnProperty.call(message, "exitCode") && message.exitCode !== 0)
            writer.uint32(/* id 2, wireType 0 =*/16).int32(message.exitCode);
        if (message.error != null && $Object.hasOwnProperty.call(message, "error") && message.error !== "")
            writer.uint32(/* id 3, wireType 2 =*/26).string(message.error);
        if (message.$unknowns != null && $Object.hasOwnProperty.call(message, "$unknowns"))
            for (let i = 0; i < message.$unknowns.length; ++i)
                writer.raw(message.$unknowns[i]);
        return writer;
    };

    /**
     * Encodes the specified gs_pipeline_output message, length delimited. Does not implicitly {@link gs_pipeline_output.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_pipeline_output
     * @static
     * @param {gs_pipeline_output.$Properties} message gs_pipeline_output message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_pipeline_output.encodeDelimited = function(message, writer) {
        return this.encode(message, (writer || $Writer.create()).fork()).ldelim();
    };

    /**
     * Decodes a gs_pipeline_output message from the specified reader or buffer.
     * @function decode
     * @memberof gs_pipeline_output
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_pipeline_output & gs_pipeline_output.$Shape} gs_pipeline_output
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_pipeline_output.decode = function (reader, length, _end, _depth, _target) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $Reader.recursionLimit)
            throw $Error("max depth exceeded");
        let end, message, value;
        if (length === $undefined)
            end = reader.len;
        else {
            end = reader.pos + length;
            if (end > reader.len)
                throw $RangeError("index out of range");
            length = reader.len;
            reader.len = end;
        }
        message = _target || new $root.gs_pipeline_output();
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
                        message.output = value;
                    else
                        delete message.output;
                    continue;
                }
            case 2: {
                    if (wireType !== 0)
                        break;
                    if (value = reader.int32())
                        message.exitCode = value;
                    else
                        delete message.exitCode;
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
        if (length !== $undefined) {
            if (reader.pos !== end)
                throw $RangeError("index out of range");
            reader.len = length;
        }
        if (_end !== $undefined)
            throw $Error("missing end group");
        return message;
    };

    /**
     * Decodes a gs_pipeline_output message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_pipeline_output
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_pipeline_output & gs_pipeline_output.$Shape} gs_pipeline_output
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_pipeline_output.decodeDelimited = function(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a gs_pipeline_output message.
     * @function verify
     * @memberof gs_pipeline_output
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    gs_pipeline_output.verify = function (message, _depth) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            return "max depth exceeded";
        if (message.output != null && $Object.hasOwnProperty.call(message, "output"))
            if (!$util.isString(message.output))
                return "output: string expected";
        if (message.exitCode != null && $Object.hasOwnProperty.call(message, "exitCode"))
            if (!$util.isInteger(message.exitCode))
                return "exitCode: integer expected";
        if (message.error != null && $Object.hasOwnProperty.call(message, "error"))
            if (!$util.isString(message.error))
                return "error: string expected";
        return null;
    };

    /**
     * Creates a gs_pipeline_output message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof gs_pipeline_output
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {gs_pipeline_output} gs_pipeline_output
     */
    gs_pipeline_output.fromObject = function (object, _depth) {
        if (object instanceof $root.gs_pipeline_output)
            return object;
        if (!$util.isObject(object))
            throw $TypeError(".gs_pipeline_output: object expected");
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let message = new $root.gs_pipeline_output();
        if (object.output != null)
            if (typeof object.output !== "string" || object.output.length)
                message.output = $String(object.output);
        if (object.exitCode != null)
            if ($Number(object.exitCode) !== 0)
                message.exitCode = object.exitCode | 0;
        if (object.error != null)
            if (typeof object.error !== "string" || object.error.length)
                message.error = $String(object.error);
        return message;
    };

    /**
     * Creates a plain object from a gs_pipeline_output message. Also converts values to other types if specified.
     * @function toObject
     * @memberof gs_pipeline_output
     * @static
     * @param {gs_pipeline_output} message gs_pipeline_output
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    gs_pipeline_output.toObject = function (message, options, _depth) {
        if (!options)
            options = {};
        if (_depth === $undefined)
            _depth = 0;
        if (_depth > $util.recursionLimit)
            throw $Error("max depth exceeded");
        let object = {};
        if (options.defaults) {
            object.output = "";
            object.exitCode = 0;
            object.error = "";
        }
        if (message.output != null && $Object.hasOwnProperty.call(message, "output"))
            object.output = message.output;
        if (message.exitCode != null && $Object.hasOwnProperty.call(message, "exitCode"))
            object.exitCode = message.exitCode;
        if (message.error != null && $Object.hasOwnProperty.call(message, "error"))
            object.error = message.error;
        return object;
    };

    /**
     * Converts this gs_pipeline_output to JSON.
     * @function toJSON
     * @memberof gs_pipeline_output
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    gs_pipeline_output.prototype.toJSON = function() {
        return gs_pipeline_output.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the type url for gs_pipeline_output
     * @function getTypeUrl
     * @memberof gs_pipeline_output
     * @static
     * @param {string} [prefix] Custom type url prefix, defaults to `"type.googleapis.com"`
     * @returns {string} The type url
     */
    gs_pipeline_output.getTypeUrl = function(prefix) {
        if (prefix === $undefined)
            prefix = "type.googleapis.com";
        return prefix + "/gs_pipeline_output";
    };

    return gs_pipeline_output;
})();

export {
  $root as default
};
