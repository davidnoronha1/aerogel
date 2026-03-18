/*eslint-disable block-scoped-var, id-length, no-control-regex, no-magic-numbers, no-prototype-builtins, no-redeclare, no-shadow, no-var, sort-vars*/
import * as $protobuf from "protobufjs/minimal";

// Common aliases
const $Reader = $protobuf.Reader, $Writer = $protobuf.Writer, $util = $protobuf.util;

// Exported root namespace
const $root = $protobuf.roots["default"] || ($protobuf.roots["default"] = {});

export const gs_info = $root.gs_info = (() => {

    /**
     * Properties of a gs_info.
     * @exports Igs_info
     * @interface Igs_info
     * @property {string|null} [version] gs_info version
     */

    /**
     * Constructs a new gs_info.
     * @exports gs_info
     * @classdesc Represents a gs_info.
     * @implements Igs_info
     * @constructor
     * @param {Igs_info=} [properties] Properties to set
     */
    function gs_info(properties) {
        if (properties)
            for (let keys = Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null)
                    this[keys[i]] = properties[keys[i]];
    }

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
     * @param {Igs_info=} [properties] Properties to set
     * @returns {gs_info} gs_info instance
     */
    gs_info.create = function create(properties) {
        return new gs_info(properties);
    };

    /**
     * Encodes the specified gs_info message. Does not implicitly {@link gs_info.verify|verify} messages.
     * @function encode
     * @memberof gs_info
     * @static
     * @param {Igs_info} message gs_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_info.encode = function encode(message, writer) {
        if (!writer)
            writer = $Writer.create();
        if (message.version != null && Object.hasOwnProperty.call(message, "version"))
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.version);
        return writer;
    };

    /**
     * Encodes the specified gs_info message, length delimited. Does not implicitly {@link gs_info.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_info
     * @static
     * @param {Igs_info} message gs_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_info.encodeDelimited = function encodeDelimited(message, writer) {
        return this.encode(message, writer).ldelim();
    };

    /**
     * Decodes a gs_info message from the specified reader or buffer.
     * @function decode
     * @memberof gs_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_info} gs_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_info.decode = function decode(reader, length, error) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        let end = length === undefined ? reader.len : reader.pos + length, message = new $root.gs_info();
        while (reader.pos < end) {
            let tag = reader.uint32();
            if (tag === error)
                break;
            switch (tag >>> 3) {
            case 1: {
                    message.version = reader.string();
                    break;
                }
            default:
                reader.skipType(tag & 7);
                break;
            }
        }
        return message;
    };

    /**
     * Decodes a gs_info message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_info} gs_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_info.decodeDelimited = function decodeDelimited(reader) {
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
    gs_info.verify = function verify(message) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (message.version != null && message.hasOwnProperty("version"))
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
    gs_info.fromObject = function fromObject(object) {
        if (object instanceof $root.gs_info)
            return object;
        let message = new $root.gs_info();
        if (object.version != null)
            message.version = String(object.version);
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
    gs_info.toObject = function toObject(message, options) {
        if (!options)
            options = {};
        let object = {};
        if (options.defaults)
            object.version = "";
        if (message.version != null && message.hasOwnProperty("version"))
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
    gs_info.prototype.toJSON = function toJSON() {
        return this.constructor.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the default type url for gs_info
     * @function getTypeUrl
     * @memberof gs_info
     * @static
     * @param {string} [typeUrlPrefix] your custom typeUrlPrefix(default "type.googleapis.com")
     * @returns {string} The default type url
     */
    gs_info.getTypeUrl = function getTypeUrl(typeUrlPrefix) {
        if (typeUrlPrefix === undefined) {
            typeUrlPrefix = "type.googleapis.com";
        }
        return typeUrlPrefix + "/gs_info";
    };

    return gs_info;
})();

export const gs_capability = $root.gs_capability = (() => {

    /**
     * Properties of a gs_capability.
     * @exports Igs_capability
     * @interface Igs_capability
     * @property {string|null} [name] gs_capability name
     * @property {string|null} [features] gs_capability features
     * @property {Object.<string,string>|null} [fields] gs_capability fields
     */

    /**
     * Constructs a new gs_capability.
     * @exports gs_capability
     * @classdesc Represents a gs_capability.
     * @implements Igs_capability
     * @constructor
     * @param {Igs_capability=} [properties] Properties to set
     */
    function gs_capability(properties) {
        this.fields = {};
        if (properties)
            for (let keys = Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null)
                    this[keys[i]] = properties[keys[i]];
    }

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
     * @param {Igs_capability=} [properties] Properties to set
     * @returns {gs_capability} gs_capability instance
     */
    gs_capability.create = function create(properties) {
        return new gs_capability(properties);
    };

    /**
     * Encodes the specified gs_capability message. Does not implicitly {@link gs_capability.verify|verify} messages.
     * @function encode
     * @memberof gs_capability
     * @static
     * @param {Igs_capability} message gs_capability message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_capability.encode = function encode(message, writer) {
        if (!writer)
            writer = $Writer.create();
        if (message.name != null && Object.hasOwnProperty.call(message, "name"))
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.name);
        if (message.fields != null && Object.hasOwnProperty.call(message, "fields"))
            for (let keys = Object.keys(message.fields), i = 0; i < keys.length; ++i)
                writer.uint32(/* id 2, wireType 2 =*/18).fork().uint32(/* id 1, wireType 2 =*/10).string(keys[i]).uint32(/* id 2, wireType 2 =*/18).string(message.fields[keys[i]]).ldelim();
        if (message.features != null && Object.hasOwnProperty.call(message, "features"))
            writer.uint32(/* id 3, wireType 2 =*/26).string(message.features);
        return writer;
    };

    /**
     * Encodes the specified gs_capability message, length delimited. Does not implicitly {@link gs_capability.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_capability
     * @static
     * @param {Igs_capability} message gs_capability message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_capability.encodeDelimited = function encodeDelimited(message, writer) {
        return this.encode(message, writer).ldelim();
    };

    /**
     * Decodes a gs_capability message from the specified reader or buffer.
     * @function decode
     * @memberof gs_capability
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_capability} gs_capability
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_capability.decode = function decode(reader, length, error) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        let end = length === undefined ? reader.len : reader.pos + length, message = new $root.gs_capability(), key, value;
        while (reader.pos < end) {
            let tag = reader.uint32();
            if (tag === error)
                break;
            switch (tag >>> 3) {
            case 1: {
                    message.name = reader.string();
                    break;
                }
            case 3: {
                    message.features = reader.string();
                    break;
                }
            case 2: {
                    if (message.fields === $util.emptyObject)
                        message.fields = {};
                    let end2 = reader.uint32() + reader.pos;
                    key = "";
                    value = "";
                    while (reader.pos < end2) {
                        let tag2 = reader.uint32();
                        switch (tag2 >>> 3) {
                        case 1:
                            key = reader.string();
                            break;
                        case 2:
                            value = reader.string();
                            break;
                        default:
                            reader.skipType(tag2 & 7);
                            break;
                        }
                    }
                    message.fields[key] = value;
                    break;
                }
            default:
                reader.skipType(tag & 7);
                break;
            }
        }
        return message;
    };

    /**
     * Decodes a gs_capability message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_capability
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_capability} gs_capability
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_capability.decodeDelimited = function decodeDelimited(reader) {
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
    gs_capability.verify = function verify(message) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (message.name != null && message.hasOwnProperty("name"))
            if (!$util.isString(message.name))
                return "name: string expected";
        if (message.features != null && message.hasOwnProperty("features"))
            if (!$util.isString(message.features))
                return "features: string expected";
        if (message.fields != null && message.hasOwnProperty("fields")) {
            if (!$util.isObject(message.fields))
                return "fields: object expected";
            let key = Object.keys(message.fields);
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
    gs_capability.fromObject = function fromObject(object) {
        if (object instanceof $root.gs_capability)
            return object;
        let message = new $root.gs_capability();
        if (object.name != null)
            message.name = String(object.name);
        if (object.features != null)
            message.features = String(object.features);
        if (object.fields) {
            if (typeof object.fields !== "object")
                throw TypeError(".gs_capability.fields: object expected");
            message.fields = {};
            for (let keys = Object.keys(object.fields), i = 0; i < keys.length; ++i)
                message.fields[keys[i]] = String(object.fields[keys[i]]);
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
    gs_capability.toObject = function toObject(message, options) {
        if (!options)
            options = {};
        let object = {};
        if (options.objects || options.defaults)
            object.fields = {};
        if (options.defaults) {
            object.name = "";
            object.features = "";
        }
        if (message.name != null && message.hasOwnProperty("name"))
            object.name = message.name;
        let keys2;
        if (message.fields && (keys2 = Object.keys(message.fields)).length) {
            object.fields = {};
            for (let j = 0; j < keys2.length; ++j)
                object.fields[keys2[j]] = message.fields[keys2[j]];
        }
        if (message.features != null && message.hasOwnProperty("features"))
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
    gs_capability.prototype.toJSON = function toJSON() {
        return this.constructor.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the default type url for gs_capability
     * @function getTypeUrl
     * @memberof gs_capability
     * @static
     * @param {string} [typeUrlPrefix] your custom typeUrlPrefix(default "type.googleapis.com")
     * @returns {string} The default type url
     */
    gs_capability.getTypeUrl = function getTypeUrl(typeUrlPrefix) {
        if (typeUrlPrefix === undefined) {
            typeUrlPrefix = "type.googleapis.com";
        }
        return typeUrlPrefix + "/gs_capability";
    };

    return gs_capability;
})();

export const gs_pad_info = $root.gs_pad_info = (() => {

    /**
     * Properties of a gs_pad_info.
     * @exports Igs_pad_info
     * @interface Igs_pad_info
     * @property {string|null} [name] gs_pad_info name
     * @property {string|null} [presence] gs_pad_info presence
     * @property {string|null} [direction] gs_pad_info direction
     * @property {Array.<Igs_capability>|null} [caps] gs_pad_info caps
     */

    /**
     * Constructs a new gs_pad_info.
     * @exports gs_pad_info
     * @classdesc Represents a gs_pad_info.
     * @implements Igs_pad_info
     * @constructor
     * @param {Igs_pad_info=} [properties] Properties to set
     */
    function gs_pad_info(properties) {
        this.caps = [];
        if (properties)
            for (let keys = Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null)
                    this[keys[i]] = properties[keys[i]];
    }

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
     * @member {Array.<Igs_capability>} caps
     * @memberof gs_pad_info
     * @instance
     */
    gs_pad_info.prototype.caps = $util.emptyArray;

    /**
     * Creates a new gs_pad_info instance using the specified properties.
     * @function create
     * @memberof gs_pad_info
     * @static
     * @param {Igs_pad_info=} [properties] Properties to set
     * @returns {gs_pad_info} gs_pad_info instance
     */
    gs_pad_info.create = function create(properties) {
        return new gs_pad_info(properties);
    };

    /**
     * Encodes the specified gs_pad_info message. Does not implicitly {@link gs_pad_info.verify|verify} messages.
     * @function encode
     * @memberof gs_pad_info
     * @static
     * @param {Igs_pad_info} message gs_pad_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_pad_info.encode = function encode(message, writer) {
        if (!writer)
            writer = $Writer.create();
        if (message.name != null && Object.hasOwnProperty.call(message, "name"))
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.name);
        if (message.presence != null && Object.hasOwnProperty.call(message, "presence"))
            writer.uint32(/* id 2, wireType 2 =*/18).string(message.presence);
        if (message.direction != null && Object.hasOwnProperty.call(message, "direction"))
            writer.uint32(/* id 3, wireType 2 =*/26).string(message.direction);
        if (message.caps != null && message.caps.length)
            for (let i = 0; i < message.caps.length; ++i)
                $root.gs_capability.encode(message.caps[i], writer.uint32(/* id 4, wireType 2 =*/34).fork()).ldelim();
        return writer;
    };

    /**
     * Encodes the specified gs_pad_info message, length delimited. Does not implicitly {@link gs_pad_info.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_pad_info
     * @static
     * @param {Igs_pad_info} message gs_pad_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_pad_info.encodeDelimited = function encodeDelimited(message, writer) {
        return this.encode(message, writer).ldelim();
    };

    /**
     * Decodes a gs_pad_info message from the specified reader or buffer.
     * @function decode
     * @memberof gs_pad_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_pad_info} gs_pad_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_pad_info.decode = function decode(reader, length, error) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        let end = length === undefined ? reader.len : reader.pos + length, message = new $root.gs_pad_info();
        while (reader.pos < end) {
            let tag = reader.uint32();
            if (tag === error)
                break;
            switch (tag >>> 3) {
            case 1: {
                    message.name = reader.string();
                    break;
                }
            case 2: {
                    message.presence = reader.string();
                    break;
                }
            case 3: {
                    message.direction = reader.string();
                    break;
                }
            case 4: {
                    if (!(message.caps && message.caps.length))
                        message.caps = [];
                    message.caps.push($root.gs_capability.decode(reader, reader.uint32()));
                    break;
                }
            default:
                reader.skipType(tag & 7);
                break;
            }
        }
        return message;
    };

    /**
     * Decodes a gs_pad_info message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_pad_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_pad_info} gs_pad_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_pad_info.decodeDelimited = function decodeDelimited(reader) {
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
    gs_pad_info.verify = function verify(message) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (message.name != null && message.hasOwnProperty("name"))
            if (!$util.isString(message.name))
                return "name: string expected";
        if (message.presence != null && message.hasOwnProperty("presence"))
            if (!$util.isString(message.presence))
                return "presence: string expected";
        if (message.direction != null && message.hasOwnProperty("direction"))
            if (!$util.isString(message.direction))
                return "direction: string expected";
        if (message.caps != null && message.hasOwnProperty("caps")) {
            if (!Array.isArray(message.caps))
                return "caps: array expected";
            for (let i = 0; i < message.caps.length; ++i) {
                let error = $root.gs_capability.verify(message.caps[i]);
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
    gs_pad_info.fromObject = function fromObject(object) {
        if (object instanceof $root.gs_pad_info)
            return object;
        let message = new $root.gs_pad_info();
        if (object.name != null)
            message.name = String(object.name);
        if (object.presence != null)
            message.presence = String(object.presence);
        if (object.direction != null)
            message.direction = String(object.direction);
        if (object.caps) {
            if (!Array.isArray(object.caps))
                throw TypeError(".gs_pad_info.caps: array expected");
            message.caps = [];
            for (let i = 0; i < object.caps.length; ++i) {
                if (typeof object.caps[i] !== "object")
                    throw TypeError(".gs_pad_info.caps: object expected");
                message.caps[i] = $root.gs_capability.fromObject(object.caps[i]);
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
    gs_pad_info.toObject = function toObject(message, options) {
        if (!options)
            options = {};
        let object = {};
        if (options.arrays || options.defaults)
            object.caps = [];
        if (options.defaults) {
            object.name = "";
            object.presence = "";
            object.direction = "";
        }
        if (message.name != null && message.hasOwnProperty("name"))
            object.name = message.name;
        if (message.presence != null && message.hasOwnProperty("presence"))
            object.presence = message.presence;
        if (message.direction != null && message.hasOwnProperty("direction"))
            object.direction = message.direction;
        if (message.caps && message.caps.length) {
            object.caps = [];
            for (let j = 0; j < message.caps.length; ++j)
                object.caps[j] = $root.gs_capability.toObject(message.caps[j], options);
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
    gs_pad_info.prototype.toJSON = function toJSON() {
        return this.constructor.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the default type url for gs_pad_info
     * @function getTypeUrl
     * @memberof gs_pad_info
     * @static
     * @param {string} [typeUrlPrefix] your custom typeUrlPrefix(default "type.googleapis.com")
     * @returns {string} The default type url
     */
    gs_pad_info.getTypeUrl = function getTypeUrl(typeUrlPrefix) {
        if (typeUrlPrefix === undefined) {
            typeUrlPrefix = "type.googleapis.com";
        }
        return typeUrlPrefix + "/gs_pad_info";
    };

    return gs_pad_info;
})();

export const gs_element_info = $root.gs_element_info = (() => {

    /**
     * Properties of a gs_element_info.
     * @exports Igs_element_info
     * @interface Igs_element_info
     * @property {string|null} [longname] gs_element_info longname
     * @property {string|null} [name] gs_element_info name
     * @property {string|null} ["class"] gs_element_info class
     * @property {string|null} [iconName] gs_element_info iconName
     * @property {string|null} [description] gs_element_info description
     * @property {string|null} [documentationUri] gs_element_info documentationUri
     * @property {Array.<Igs_pad_info>|null} [inputPads] gs_element_info inputPads
     * @property {Array.<Igs_pad_info>|null} [outputPads] gs_element_info outputPads
     * @property {Array.<Igs_option_info>|null} [options] gs_element_info options
     */

    /**
     * Constructs a new gs_element_info.
     * @exports gs_element_info
     * @classdesc Represents a gs_element_info.
     * @implements Igs_element_info
     * @constructor
     * @param {Igs_element_info=} [properties] Properties to set
     */
    function gs_element_info(properties) {
        this.inputPads = [];
        this.outputPads = [];
        this.options = [];
        if (properties)
            for (let keys = Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null)
                    this[keys[i]] = properties[keys[i]];
    }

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
     * @member {Array.<Igs_pad_info>} inputPads
     * @memberof gs_element_info
     * @instance
     */
    gs_element_info.prototype.inputPads = $util.emptyArray;

    /**
     * gs_element_info outputPads.
     * @member {Array.<Igs_pad_info>} outputPads
     * @memberof gs_element_info
     * @instance
     */
    gs_element_info.prototype.outputPads = $util.emptyArray;

    /**
     * gs_element_info options.
     * @member {Array.<Igs_option_info>} options
     * @memberof gs_element_info
     * @instance
     */
    gs_element_info.prototype.options = $util.emptyArray;

    /**
     * Creates a new gs_element_info instance using the specified properties.
     * @function create
     * @memberof gs_element_info
     * @static
     * @param {Igs_element_info=} [properties] Properties to set
     * @returns {gs_element_info} gs_element_info instance
     */
    gs_element_info.create = function create(properties) {
        return new gs_element_info(properties);
    };

    /**
     * Encodes the specified gs_element_info message. Does not implicitly {@link gs_element_info.verify|verify} messages.
     * @function encode
     * @memberof gs_element_info
     * @static
     * @param {Igs_element_info} message gs_element_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_element_info.encode = function encode(message, writer) {
        if (!writer)
            writer = $Writer.create();
        if (message.longname != null && Object.hasOwnProperty.call(message, "longname"))
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.longname);
        if (message["class"] != null && Object.hasOwnProperty.call(message, "class"))
            writer.uint32(/* id 2, wireType 2 =*/18).string(message["class"]);
        if (message.iconName != null && Object.hasOwnProperty.call(message, "iconName"))
            writer.uint32(/* id 3, wireType 2 =*/26).string(message.iconName);
        if (message.description != null && Object.hasOwnProperty.call(message, "description"))
            writer.uint32(/* id 4, wireType 2 =*/34).string(message.description);
        if (message.documentationUri != null && Object.hasOwnProperty.call(message, "documentationUri"))
            writer.uint32(/* id 5, wireType 2 =*/42).string(message.documentationUri);
        if (message.name != null && Object.hasOwnProperty.call(message, "name"))
            writer.uint32(/* id 6, wireType 2 =*/50).string(message.name);
        if (message.inputPads != null && message.inputPads.length)
            for (let i = 0; i < message.inputPads.length; ++i)
                $root.gs_pad_info.encode(message.inputPads[i], writer.uint32(/* id 7, wireType 2 =*/58).fork()).ldelim();
        if (message.outputPads != null && message.outputPads.length)
            for (let i = 0; i < message.outputPads.length; ++i)
                $root.gs_pad_info.encode(message.outputPads[i], writer.uint32(/* id 8, wireType 2 =*/66).fork()).ldelim();
        if (message.options != null && message.options.length)
            for (let i = 0; i < message.options.length; ++i)
                $root.gs_option_info.encode(message.options[i], writer.uint32(/* id 9, wireType 2 =*/74).fork()).ldelim();
        return writer;
    };

    /**
     * Encodes the specified gs_element_info message, length delimited. Does not implicitly {@link gs_element_info.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_element_info
     * @static
     * @param {Igs_element_info} message gs_element_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_element_info.encodeDelimited = function encodeDelimited(message, writer) {
        return this.encode(message, writer).ldelim();
    };

    /**
     * Decodes a gs_element_info message from the specified reader or buffer.
     * @function decode
     * @memberof gs_element_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_element_info} gs_element_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_element_info.decode = function decode(reader, length, error) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        let end = length === undefined ? reader.len : reader.pos + length, message = new $root.gs_element_info();
        while (reader.pos < end) {
            let tag = reader.uint32();
            if (tag === error)
                break;
            switch (tag >>> 3) {
            case 1: {
                    message.longname = reader.string();
                    break;
                }
            case 6: {
                    message.name = reader.string();
                    break;
                }
            case 2: {
                    message["class"] = reader.string();
                    break;
                }
            case 3: {
                    message.iconName = reader.string();
                    break;
                }
            case 4: {
                    message.description = reader.string();
                    break;
                }
            case 5: {
                    message.documentationUri = reader.string();
                    break;
                }
            case 7: {
                    if (!(message.inputPads && message.inputPads.length))
                        message.inputPads = [];
                    message.inputPads.push($root.gs_pad_info.decode(reader, reader.uint32()));
                    break;
                }
            case 8: {
                    if (!(message.outputPads && message.outputPads.length))
                        message.outputPads = [];
                    message.outputPads.push($root.gs_pad_info.decode(reader, reader.uint32()));
                    break;
                }
            case 9: {
                    if (!(message.options && message.options.length))
                        message.options = [];
                    message.options.push($root.gs_option_info.decode(reader, reader.uint32()));
                    break;
                }
            default:
                reader.skipType(tag & 7);
                break;
            }
        }
        return message;
    };

    /**
     * Decodes a gs_element_info message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_element_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_element_info} gs_element_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_element_info.decodeDelimited = function decodeDelimited(reader) {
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
    gs_element_info.verify = function verify(message) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (message.longname != null && message.hasOwnProperty("longname"))
            if (!$util.isString(message.longname))
                return "longname: string expected";
        if (message.name != null && message.hasOwnProperty("name"))
            if (!$util.isString(message.name))
                return "name: string expected";
        if (message["class"] != null && message.hasOwnProperty("class"))
            if (!$util.isString(message["class"]))
                return "class: string expected";
        if (message.iconName != null && message.hasOwnProperty("iconName"))
            if (!$util.isString(message.iconName))
                return "iconName: string expected";
        if (message.description != null && message.hasOwnProperty("description"))
            if (!$util.isString(message.description))
                return "description: string expected";
        if (message.documentationUri != null && message.hasOwnProperty("documentationUri"))
            if (!$util.isString(message.documentationUri))
                return "documentationUri: string expected";
        if (message.inputPads != null && message.hasOwnProperty("inputPads")) {
            if (!Array.isArray(message.inputPads))
                return "inputPads: array expected";
            for (let i = 0; i < message.inputPads.length; ++i) {
                let error = $root.gs_pad_info.verify(message.inputPads[i]);
                if (error)
                    return "inputPads." + error;
            }
        }
        if (message.outputPads != null && message.hasOwnProperty("outputPads")) {
            if (!Array.isArray(message.outputPads))
                return "outputPads: array expected";
            for (let i = 0; i < message.outputPads.length; ++i) {
                let error = $root.gs_pad_info.verify(message.outputPads[i]);
                if (error)
                    return "outputPads." + error;
            }
        }
        if (message.options != null && message.hasOwnProperty("options")) {
            if (!Array.isArray(message.options))
                return "options: array expected";
            for (let i = 0; i < message.options.length; ++i) {
                let error = $root.gs_option_info.verify(message.options[i]);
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
    gs_element_info.fromObject = function fromObject(object) {
        if (object instanceof $root.gs_element_info)
            return object;
        let message = new $root.gs_element_info();
        if (object.longname != null)
            message.longname = String(object.longname);
        if (object.name != null)
            message.name = String(object.name);
        if (object["class"] != null)
            message["class"] = String(object["class"]);
        if (object.iconName != null)
            message.iconName = String(object.iconName);
        if (object.description != null)
            message.description = String(object.description);
        if (object.documentationUri != null)
            message.documentationUri = String(object.documentationUri);
        if (object.inputPads) {
            if (!Array.isArray(object.inputPads))
                throw TypeError(".gs_element_info.inputPads: array expected");
            message.inputPads = [];
            for (let i = 0; i < object.inputPads.length; ++i) {
                if (typeof object.inputPads[i] !== "object")
                    throw TypeError(".gs_element_info.inputPads: object expected");
                message.inputPads[i] = $root.gs_pad_info.fromObject(object.inputPads[i]);
            }
        }
        if (object.outputPads) {
            if (!Array.isArray(object.outputPads))
                throw TypeError(".gs_element_info.outputPads: array expected");
            message.outputPads = [];
            for (let i = 0; i < object.outputPads.length; ++i) {
                if (typeof object.outputPads[i] !== "object")
                    throw TypeError(".gs_element_info.outputPads: object expected");
                message.outputPads[i] = $root.gs_pad_info.fromObject(object.outputPads[i]);
            }
        }
        if (object.options) {
            if (!Array.isArray(object.options))
                throw TypeError(".gs_element_info.options: array expected");
            message.options = [];
            for (let i = 0; i < object.options.length; ++i) {
                if (typeof object.options[i] !== "object")
                    throw TypeError(".gs_element_info.options: object expected");
                message.options[i] = $root.gs_option_info.fromObject(object.options[i]);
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
    gs_element_info.toObject = function toObject(message, options) {
        if (!options)
            options = {};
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
        if (message.longname != null && message.hasOwnProperty("longname"))
            object.longname = message.longname;
        if (message["class"] != null && message.hasOwnProperty("class"))
            object["class"] = message["class"];
        if (message.iconName != null && message.hasOwnProperty("iconName"))
            object.iconName = message.iconName;
        if (message.description != null && message.hasOwnProperty("description"))
            object.description = message.description;
        if (message.documentationUri != null && message.hasOwnProperty("documentationUri"))
            object.documentationUri = message.documentationUri;
        if (message.name != null && message.hasOwnProperty("name"))
            object.name = message.name;
        if (message.inputPads && message.inputPads.length) {
            object.inputPads = [];
            for (let j = 0; j < message.inputPads.length; ++j)
                object.inputPads[j] = $root.gs_pad_info.toObject(message.inputPads[j], options);
        }
        if (message.outputPads && message.outputPads.length) {
            object.outputPads = [];
            for (let j = 0; j < message.outputPads.length; ++j)
                object.outputPads[j] = $root.gs_pad_info.toObject(message.outputPads[j], options);
        }
        if (message.options && message.options.length) {
            object.options = [];
            for (let j = 0; j < message.options.length; ++j)
                object.options[j] = $root.gs_option_info.toObject(message.options[j], options);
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
    gs_element_info.prototype.toJSON = function toJSON() {
        return this.constructor.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the default type url for gs_element_info
     * @function getTypeUrl
     * @memberof gs_element_info
     * @static
     * @param {string} [typeUrlPrefix] your custom typeUrlPrefix(default "type.googleapis.com")
     * @returns {string} The default type url
     */
    gs_element_info.getTypeUrl = function getTypeUrl(typeUrlPrefix) {
        if (typeUrlPrefix === undefined) {
            typeUrlPrefix = "type.googleapis.com";
        }
        return typeUrlPrefix + "/gs_element_info";
    };

    return gs_element_info;
})();

export const gs_option_info = $root.gs_option_info = (() => {

    /**
     * Properties of a gs_option_info.
     * @exports Igs_option_info
     * @interface Igs_option_info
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
     */

    /**
     * Constructs a new gs_option_info.
     * @exports gs_option_info
     * @classdesc Represents a gs_option_info.
     * @implements Igs_option_info
     * @constructor
     * @param {Igs_option_info=} [properties] Properties to set
     */
    function gs_option_info(properties) {
        this.enumValues = [];
        if (properties)
            for (let keys = Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null)
                    this[keys[i]] = properties[keys[i]];
    }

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
     * @param {Igs_option_info=} [properties] Properties to set
     * @returns {gs_option_info} gs_option_info instance
     */
    gs_option_info.create = function create(properties) {
        return new gs_option_info(properties);
    };

    /**
     * Encodes the specified gs_option_info message. Does not implicitly {@link gs_option_info.verify|verify} messages.
     * @function encode
     * @memberof gs_option_info
     * @static
     * @param {Igs_option_info} message gs_option_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_option_info.encode = function encode(message, writer) {
        if (!writer)
            writer = $Writer.create();
        if (message.name != null && Object.hasOwnProperty.call(message, "name"))
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.name);
        if (message.nick != null && Object.hasOwnProperty.call(message, "nick"))
            writer.uint32(/* id 2, wireType 2 =*/18).string(message.nick);
        if (message.blurb != null && Object.hasOwnProperty.call(message, "blurb"))
            writer.uint32(/* id 3, wireType 2 =*/26).string(message.blurb);
        if (message.typeName != null && Object.hasOwnProperty.call(message, "typeName"))
            writer.uint32(/* id 4, wireType 2 =*/34).string(message.typeName);
        if (message.defaultValue != null && Object.hasOwnProperty.call(message, "defaultValue"))
            writer.uint32(/* id 5, wireType 2 =*/42).string(message.defaultValue);
        if (message.enumValues != null && message.enumValues.length)
            for (let i = 0; i < message.enumValues.length; ++i)
                writer.uint32(/* id 6, wireType 2 =*/50).string(message.enumValues[i]);
        if (message.intMin != null && Object.hasOwnProperty.call(message, "intMin"))
            writer.uint32(/* id 7, wireType 0 =*/56).sint64(message.intMin);
        if (message.intMax != null && Object.hasOwnProperty.call(message, "intMax"))
            writer.uint32(/* id 8, wireType 0 =*/64).sint64(message.intMax);
        if (message.doubleMin != null && Object.hasOwnProperty.call(message, "doubleMin"))
            writer.uint32(/* id 9, wireType 1 =*/73).double(message.doubleMin);
        if (message.doubleMax != null && Object.hasOwnProperty.call(message, "doubleMax"))
            writer.uint32(/* id 10, wireType 1 =*/81).double(message.doubleMax);
        return writer;
    };

    /**
     * Encodes the specified gs_option_info message, length delimited. Does not implicitly {@link gs_option_info.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_option_info
     * @static
     * @param {Igs_option_info} message gs_option_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_option_info.encodeDelimited = function encodeDelimited(message, writer) {
        return this.encode(message, writer).ldelim();
    };

    /**
     * Decodes a gs_option_info message from the specified reader or buffer.
     * @function decode
     * @memberof gs_option_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_option_info} gs_option_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_option_info.decode = function decode(reader, length, error) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        let end = length === undefined ? reader.len : reader.pos + length, message = new $root.gs_option_info();
        while (reader.pos < end) {
            let tag = reader.uint32();
            if (tag === error)
                break;
            switch (tag >>> 3) {
            case 1: {
                    message.name = reader.string();
                    break;
                }
            case 2: {
                    message.nick = reader.string();
                    break;
                }
            case 3: {
                    message.blurb = reader.string();
                    break;
                }
            case 4: {
                    message.typeName = reader.string();
                    break;
                }
            case 5: {
                    message.defaultValue = reader.string();
                    break;
                }
            case 6: {
                    if (!(message.enumValues && message.enumValues.length))
                        message.enumValues = [];
                    message.enumValues.push(reader.string());
                    break;
                }
            case 7: {
                    message.intMin = reader.sint64();
                    break;
                }
            case 8: {
                    message.intMax = reader.sint64();
                    break;
                }
            case 9: {
                    message.doubleMin = reader.double();
                    break;
                }
            case 10: {
                    message.doubleMax = reader.double();
                    break;
                }
            default:
                reader.skipType(tag & 7);
                break;
            }
        }
        return message;
    };

    /**
     * Decodes a gs_option_info message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_option_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_option_info} gs_option_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_option_info.decodeDelimited = function decodeDelimited(reader) {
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
    gs_option_info.verify = function verify(message) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (message.name != null && message.hasOwnProperty("name"))
            if (!$util.isString(message.name))
                return "name: string expected";
        if (message.nick != null && message.hasOwnProperty("nick"))
            if (!$util.isString(message.nick))
                return "nick: string expected";
        if (message.blurb != null && message.hasOwnProperty("blurb"))
            if (!$util.isString(message.blurb))
                return "blurb: string expected";
        if (message.typeName != null && message.hasOwnProperty("typeName"))
            if (!$util.isString(message.typeName))
                return "typeName: string expected";
        if (message.defaultValue != null && message.hasOwnProperty("defaultValue"))
            if (!$util.isString(message.defaultValue))
                return "defaultValue: string expected";
        if (message.enumValues != null && message.hasOwnProperty("enumValues")) {
            if (!Array.isArray(message.enumValues))
                return "enumValues: array expected";
            for (let i = 0; i < message.enumValues.length; ++i)
                if (!$util.isString(message.enumValues[i]))
                    return "enumValues: string[] expected";
        }
        if (message.intMin != null && message.hasOwnProperty("intMin"))
            if (!$util.isInteger(message.intMin) && !(message.intMin && $util.isInteger(message.intMin.low) && $util.isInteger(message.intMin.high)))
                return "intMin: integer|Long expected";
        if (message.intMax != null && message.hasOwnProperty("intMax"))
            if (!$util.isInteger(message.intMax) && !(message.intMax && $util.isInteger(message.intMax.low) && $util.isInteger(message.intMax.high)))
                return "intMax: integer|Long expected";
        if (message.doubleMin != null && message.hasOwnProperty("doubleMin"))
            if (typeof message.doubleMin !== "number")
                return "doubleMin: number expected";
        if (message.doubleMax != null && message.hasOwnProperty("doubleMax"))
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
    gs_option_info.fromObject = function fromObject(object) {
        if (object instanceof $root.gs_option_info)
            return object;
        let message = new $root.gs_option_info();
        if (object.name != null)
            message.name = String(object.name);
        if (object.nick != null)
            message.nick = String(object.nick);
        if (object.blurb != null)
            message.blurb = String(object.blurb);
        if (object.typeName != null)
            message.typeName = String(object.typeName);
        if (object.defaultValue != null)
            message.defaultValue = String(object.defaultValue);
        if (object.enumValues) {
            if (!Array.isArray(object.enumValues))
                throw TypeError(".gs_option_info.enumValues: array expected");
            message.enumValues = [];
            for (let i = 0; i < object.enumValues.length; ++i)
                message.enumValues[i] = String(object.enumValues[i]);
        }
        if (object.intMin != null)
            if ($util.Long)
                (message.intMin = $util.Long.fromValue(object.intMin)).unsigned = false;
            else if (typeof object.intMin === "string")
                message.intMin = parseInt(object.intMin, 10);
            else if (typeof object.intMin === "number")
                message.intMin = object.intMin;
            else if (typeof object.intMin === "object")
                message.intMin = new $util.LongBits(object.intMin.low >>> 0, object.intMin.high >>> 0).toNumber();
        if (object.intMax != null)
            if ($util.Long)
                (message.intMax = $util.Long.fromValue(object.intMax)).unsigned = false;
            else if (typeof object.intMax === "string")
                message.intMax = parseInt(object.intMax, 10);
            else if (typeof object.intMax === "number")
                message.intMax = object.intMax;
            else if (typeof object.intMax === "object")
                message.intMax = new $util.LongBits(object.intMax.low >>> 0, object.intMax.high >>> 0).toNumber();
        if (object.doubleMin != null)
            message.doubleMin = Number(object.doubleMin);
        if (object.doubleMax != null)
            message.doubleMax = Number(object.doubleMax);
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
    gs_option_info.toObject = function toObject(message, options) {
        if (!options)
            options = {};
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
                object.intMin = options.longs === String ? long.toString() : options.longs === Number ? long.toNumber() : long;
            } else
                object.intMin = options.longs === String ? "0" : 0;
            if ($util.Long) {
                let long = new $util.Long(0, 0, false);
                object.intMax = options.longs === String ? long.toString() : options.longs === Number ? long.toNumber() : long;
            } else
                object.intMax = options.longs === String ? "0" : 0;
            object.doubleMin = 0;
            object.doubleMax = 0;
        }
        if (message.name != null && message.hasOwnProperty("name"))
            object.name = message.name;
        if (message.nick != null && message.hasOwnProperty("nick"))
            object.nick = message.nick;
        if (message.blurb != null && message.hasOwnProperty("blurb"))
            object.blurb = message.blurb;
        if (message.typeName != null && message.hasOwnProperty("typeName"))
            object.typeName = message.typeName;
        if (message.defaultValue != null && message.hasOwnProperty("defaultValue"))
            object.defaultValue = message.defaultValue;
        if (message.enumValues && message.enumValues.length) {
            object.enumValues = [];
            for (let j = 0; j < message.enumValues.length; ++j)
                object.enumValues[j] = message.enumValues[j];
        }
        if (message.intMin != null && message.hasOwnProperty("intMin"))
            if (typeof message.intMin === "number")
                object.intMin = options.longs === String ? String(message.intMin) : message.intMin;
            else
                object.intMin = options.longs === String ? $util.Long.prototype.toString.call(message.intMin) : options.longs === Number ? new $util.LongBits(message.intMin.low >>> 0, message.intMin.high >>> 0).toNumber() : message.intMin;
        if (message.intMax != null && message.hasOwnProperty("intMax"))
            if (typeof message.intMax === "number")
                object.intMax = options.longs === String ? String(message.intMax) : message.intMax;
            else
                object.intMax = options.longs === String ? $util.Long.prototype.toString.call(message.intMax) : options.longs === Number ? new $util.LongBits(message.intMax.low >>> 0, message.intMax.high >>> 0).toNumber() : message.intMax;
        if (message.doubleMin != null && message.hasOwnProperty("doubleMin"))
            object.doubleMin = options.json && !isFinite(message.doubleMin) ? String(message.doubleMin) : message.doubleMin;
        if (message.doubleMax != null && message.hasOwnProperty("doubleMax"))
            object.doubleMax = options.json && !isFinite(message.doubleMax) ? String(message.doubleMax) : message.doubleMax;
        return object;
    };

    /**
     * Converts this gs_option_info to JSON.
     * @function toJSON
     * @memberof gs_option_info
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    gs_option_info.prototype.toJSON = function toJSON() {
        return this.constructor.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the default type url for gs_option_info
     * @function getTypeUrl
     * @memberof gs_option_info
     * @static
     * @param {string} [typeUrlPrefix] your custom typeUrlPrefix(default "type.googleapis.com")
     * @returns {string} The default type url
     */
    gs_option_info.getTypeUrl = function getTypeUrl(typeUrlPrefix) {
        if (typeUrlPrefix === undefined) {
            typeUrlPrefix = "type.googleapis.com";
        }
        return typeUrlPrefix + "/gs_option_info";
    };

    return gs_option_info;
})();

export const gs_elements_info = $root.gs_elements_info = (() => {

    /**
     * Properties of a gs_elements_info.
     * @exports Igs_elements_info
     * @interface Igs_elements_info
     * @property {Array.<Igs_element_info>|null} [elements] gs_elements_info elements
     */

    /**
     * Constructs a new gs_elements_info.
     * @exports gs_elements_info
     * @classdesc Represents a gs_elements_info.
     * @implements Igs_elements_info
     * @constructor
     * @param {Igs_elements_info=} [properties] Properties to set
     */
    function gs_elements_info(properties) {
        this.elements = [];
        if (properties)
            for (let keys = Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null)
                    this[keys[i]] = properties[keys[i]];
    }

    /**
     * gs_elements_info elements.
     * @member {Array.<Igs_element_info>} elements
     * @memberof gs_elements_info
     * @instance
     */
    gs_elements_info.prototype.elements = $util.emptyArray;

    /**
     * Creates a new gs_elements_info instance using the specified properties.
     * @function create
     * @memberof gs_elements_info
     * @static
     * @param {Igs_elements_info=} [properties] Properties to set
     * @returns {gs_elements_info} gs_elements_info instance
     */
    gs_elements_info.create = function create(properties) {
        return new gs_elements_info(properties);
    };

    /**
     * Encodes the specified gs_elements_info message. Does not implicitly {@link gs_elements_info.verify|verify} messages.
     * @function encode
     * @memberof gs_elements_info
     * @static
     * @param {Igs_elements_info} message gs_elements_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_elements_info.encode = function encode(message, writer) {
        if (!writer)
            writer = $Writer.create();
        if (message.elements != null && message.elements.length)
            for (let i = 0; i < message.elements.length; ++i)
                $root.gs_element_info.encode(message.elements[i], writer.uint32(/* id 1, wireType 2 =*/10).fork()).ldelim();
        return writer;
    };

    /**
     * Encodes the specified gs_elements_info message, length delimited. Does not implicitly {@link gs_elements_info.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_elements_info
     * @static
     * @param {Igs_elements_info} message gs_elements_info message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_elements_info.encodeDelimited = function encodeDelimited(message, writer) {
        return this.encode(message, writer).ldelim();
    };

    /**
     * Decodes a gs_elements_info message from the specified reader or buffer.
     * @function decode
     * @memberof gs_elements_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_elements_info} gs_elements_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_elements_info.decode = function decode(reader, length, error) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        let end = length === undefined ? reader.len : reader.pos + length, message = new $root.gs_elements_info();
        while (reader.pos < end) {
            let tag = reader.uint32();
            if (tag === error)
                break;
            switch (tag >>> 3) {
            case 1: {
                    if (!(message.elements && message.elements.length))
                        message.elements = [];
                    message.elements.push($root.gs_element_info.decode(reader, reader.uint32()));
                    break;
                }
            default:
                reader.skipType(tag & 7);
                break;
            }
        }
        return message;
    };

    /**
     * Decodes a gs_elements_info message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_elements_info
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_elements_info} gs_elements_info
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_elements_info.decodeDelimited = function decodeDelimited(reader) {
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
    gs_elements_info.verify = function verify(message) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (message.elements != null && message.hasOwnProperty("elements")) {
            if (!Array.isArray(message.elements))
                return "elements: array expected";
            for (let i = 0; i < message.elements.length; ++i) {
                let error = $root.gs_element_info.verify(message.elements[i]);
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
    gs_elements_info.fromObject = function fromObject(object) {
        if (object instanceof $root.gs_elements_info)
            return object;
        let message = new $root.gs_elements_info();
        if (object.elements) {
            if (!Array.isArray(object.elements))
                throw TypeError(".gs_elements_info.elements: array expected");
            message.elements = [];
            for (let i = 0; i < object.elements.length; ++i) {
                if (typeof object.elements[i] !== "object")
                    throw TypeError(".gs_elements_info.elements: object expected");
                message.elements[i] = $root.gs_element_info.fromObject(object.elements[i]);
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
    gs_elements_info.toObject = function toObject(message, options) {
        if (!options)
            options = {};
        let object = {};
        if (options.arrays || options.defaults)
            object.elements = [];
        if (message.elements && message.elements.length) {
            object.elements = [];
            for (let j = 0; j < message.elements.length; ++j)
                object.elements[j] = $root.gs_element_info.toObject(message.elements[j], options);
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
    gs_elements_info.prototype.toJSON = function toJSON() {
        return this.constructor.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the default type url for gs_elements_info
     * @function getTypeUrl
     * @memberof gs_elements_info
     * @static
     * @param {string} [typeUrlPrefix] your custom typeUrlPrefix(default "type.googleapis.com")
     * @returns {string} The default type url
     */
    gs_elements_info.getTypeUrl = function getTypeUrl(typeUrlPrefix) {
        if (typeUrlPrefix === undefined) {
            typeUrlPrefix = "type.googleapis.com";
        }
        return typeUrlPrefix + "/gs_elements_info";
    };

    return gs_elements_info;
})();

export const gs_run_pipeline_request = $root.gs_run_pipeline_request = (() => {

    /**
     * Properties of a gs_run_pipeline_request.
     * @exports Igs_run_pipeline_request
     * @interface Igs_run_pipeline_request
     * @property {string|null} [pipeline] gs_run_pipeline_request pipeline
     */

    /**
     * Constructs a new gs_run_pipeline_request.
     * @exports gs_run_pipeline_request
     * @classdesc Represents a gs_run_pipeline_request.
     * @implements Igs_run_pipeline_request
     * @constructor
     * @param {Igs_run_pipeline_request=} [properties] Properties to set
     */
    function gs_run_pipeline_request(properties) {
        if (properties)
            for (let keys = Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null)
                    this[keys[i]] = properties[keys[i]];
    }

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
     * @param {Igs_run_pipeline_request=} [properties] Properties to set
     * @returns {gs_run_pipeline_request} gs_run_pipeline_request instance
     */
    gs_run_pipeline_request.create = function create(properties) {
        return new gs_run_pipeline_request(properties);
    };

    /**
     * Encodes the specified gs_run_pipeline_request message. Does not implicitly {@link gs_run_pipeline_request.verify|verify} messages.
     * @function encode
     * @memberof gs_run_pipeline_request
     * @static
     * @param {Igs_run_pipeline_request} message gs_run_pipeline_request message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_run_pipeline_request.encode = function encode(message, writer) {
        if (!writer)
            writer = $Writer.create();
        if (message.pipeline != null && Object.hasOwnProperty.call(message, "pipeline"))
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.pipeline);
        return writer;
    };

    /**
     * Encodes the specified gs_run_pipeline_request message, length delimited. Does not implicitly {@link gs_run_pipeline_request.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_run_pipeline_request
     * @static
     * @param {Igs_run_pipeline_request} message gs_run_pipeline_request message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_run_pipeline_request.encodeDelimited = function encodeDelimited(message, writer) {
        return this.encode(message, writer).ldelim();
    };

    /**
     * Decodes a gs_run_pipeline_request message from the specified reader or buffer.
     * @function decode
     * @memberof gs_run_pipeline_request
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_run_pipeline_request} gs_run_pipeline_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_run_pipeline_request.decode = function decode(reader, length, error) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        let end = length === undefined ? reader.len : reader.pos + length, message = new $root.gs_run_pipeline_request();
        while (reader.pos < end) {
            let tag = reader.uint32();
            if (tag === error)
                break;
            switch (tag >>> 3) {
            case 1: {
                    message.pipeline = reader.string();
                    break;
                }
            default:
                reader.skipType(tag & 7);
                break;
            }
        }
        return message;
    };

    /**
     * Decodes a gs_run_pipeline_request message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_run_pipeline_request
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_run_pipeline_request} gs_run_pipeline_request
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_run_pipeline_request.decodeDelimited = function decodeDelimited(reader) {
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
    gs_run_pipeline_request.verify = function verify(message) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (message.pipeline != null && message.hasOwnProperty("pipeline"))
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
    gs_run_pipeline_request.fromObject = function fromObject(object) {
        if (object instanceof $root.gs_run_pipeline_request)
            return object;
        let message = new $root.gs_run_pipeline_request();
        if (object.pipeline != null)
            message.pipeline = String(object.pipeline);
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
    gs_run_pipeline_request.toObject = function toObject(message, options) {
        if (!options)
            options = {};
        let object = {};
        if (options.defaults)
            object.pipeline = "";
        if (message.pipeline != null && message.hasOwnProperty("pipeline"))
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
    gs_run_pipeline_request.prototype.toJSON = function toJSON() {
        return this.constructor.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the default type url for gs_run_pipeline_request
     * @function getTypeUrl
     * @memberof gs_run_pipeline_request
     * @static
     * @param {string} [typeUrlPrefix] your custom typeUrlPrefix(default "type.googleapis.com")
     * @returns {string} The default type url
     */
    gs_run_pipeline_request.getTypeUrl = function getTypeUrl(typeUrlPrefix) {
        if (typeUrlPrefix === undefined) {
            typeUrlPrefix = "type.googleapis.com";
        }
        return typeUrlPrefix + "/gs_run_pipeline_request";
    };

    return gs_run_pipeline_request;
})();

export const gs_pipeline_output = $root.gs_pipeline_output = (() => {

    /**
     * Properties of a gs_pipeline_output.
     * @exports Igs_pipeline_output
     * @interface Igs_pipeline_output
     * @property {string|null} [output] gs_pipeline_output output
     * @property {number|null} [exitCode] gs_pipeline_output exitCode
     * @property {string|null} [error] gs_pipeline_output error
     */

    /**
     * Constructs a new gs_pipeline_output.
     * @exports gs_pipeline_output
     * @classdesc Represents a gs_pipeline_output.
     * @implements Igs_pipeline_output
     * @constructor
     * @param {Igs_pipeline_output=} [properties] Properties to set
     */
    function gs_pipeline_output(properties) {
        if (properties)
            for (let keys = Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null)
                    this[keys[i]] = properties[keys[i]];
    }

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
     * @param {Igs_pipeline_output=} [properties] Properties to set
     * @returns {gs_pipeline_output} gs_pipeline_output instance
     */
    gs_pipeline_output.create = function create(properties) {
        return new gs_pipeline_output(properties);
    };

    /**
     * Encodes the specified gs_pipeline_output message. Does not implicitly {@link gs_pipeline_output.verify|verify} messages.
     * @function encode
     * @memberof gs_pipeline_output
     * @static
     * @param {Igs_pipeline_output} message gs_pipeline_output message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_pipeline_output.encode = function encode(message, writer) {
        if (!writer)
            writer = $Writer.create();
        if (message.output != null && Object.hasOwnProperty.call(message, "output"))
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.output);
        if (message.exitCode != null && Object.hasOwnProperty.call(message, "exitCode"))
            writer.uint32(/* id 2, wireType 0 =*/16).int32(message.exitCode);
        if (message.error != null && Object.hasOwnProperty.call(message, "error"))
            writer.uint32(/* id 3, wireType 2 =*/26).string(message.error);
        return writer;
    };

    /**
     * Encodes the specified gs_pipeline_output message, length delimited. Does not implicitly {@link gs_pipeline_output.verify|verify} messages.
     * @function encodeDelimited
     * @memberof gs_pipeline_output
     * @static
     * @param {Igs_pipeline_output} message gs_pipeline_output message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    gs_pipeline_output.encodeDelimited = function encodeDelimited(message, writer) {
        return this.encode(message, writer).ldelim();
    };

    /**
     * Decodes a gs_pipeline_output message from the specified reader or buffer.
     * @function decode
     * @memberof gs_pipeline_output
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {gs_pipeline_output} gs_pipeline_output
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_pipeline_output.decode = function decode(reader, length, error) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        let end = length === undefined ? reader.len : reader.pos + length, message = new $root.gs_pipeline_output();
        while (reader.pos < end) {
            let tag = reader.uint32();
            if (tag === error)
                break;
            switch (tag >>> 3) {
            case 1: {
                    message.output = reader.string();
                    break;
                }
            case 2: {
                    message.exitCode = reader.int32();
                    break;
                }
            case 3: {
                    message.error = reader.string();
                    break;
                }
            default:
                reader.skipType(tag & 7);
                break;
            }
        }
        return message;
    };

    /**
     * Decodes a gs_pipeline_output message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof gs_pipeline_output
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {gs_pipeline_output} gs_pipeline_output
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    gs_pipeline_output.decodeDelimited = function decodeDelimited(reader) {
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
    gs_pipeline_output.verify = function verify(message) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (message.output != null && message.hasOwnProperty("output"))
            if (!$util.isString(message.output))
                return "output: string expected";
        if (message.exitCode != null && message.hasOwnProperty("exitCode"))
            if (!$util.isInteger(message.exitCode))
                return "exitCode: integer expected";
        if (message.error != null && message.hasOwnProperty("error"))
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
    gs_pipeline_output.fromObject = function fromObject(object) {
        if (object instanceof $root.gs_pipeline_output)
            return object;
        let message = new $root.gs_pipeline_output();
        if (object.output != null)
            message.output = String(object.output);
        if (object.exitCode != null)
            message.exitCode = object.exitCode | 0;
        if (object.error != null)
            message.error = String(object.error);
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
    gs_pipeline_output.toObject = function toObject(message, options) {
        if (!options)
            options = {};
        let object = {};
        if (options.defaults) {
            object.output = "";
            object.exitCode = 0;
            object.error = "";
        }
        if (message.output != null && message.hasOwnProperty("output"))
            object.output = message.output;
        if (message.exitCode != null && message.hasOwnProperty("exitCode"))
            object.exitCode = message.exitCode;
        if (message.error != null && message.hasOwnProperty("error"))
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
    gs_pipeline_output.prototype.toJSON = function toJSON() {
        return this.constructor.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the default type url for gs_pipeline_output
     * @function getTypeUrl
     * @memberof gs_pipeline_output
     * @static
     * @param {string} [typeUrlPrefix] your custom typeUrlPrefix(default "type.googleapis.com")
     * @returns {string} The default type url
     */
    gs_pipeline_output.getTypeUrl = function getTypeUrl(typeUrlPrefix) {
        if (typeUrlPrefix === undefined) {
            typeUrlPrefix = "type.googleapis.com";
        }
        return typeUrlPrefix + "/gs_pipeline_output";
    };

    return gs_pipeline_output;
})();

export { $root as default };
