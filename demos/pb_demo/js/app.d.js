/*eslint-disable block-scoped-var, id-length, no-control-regex, no-magic-numbers, no-prototype-builtins, no-redeclare, no-shadow, no-var, sort-vars*/
"use strict";

var $protobuf = require("protobufjs/minimal");

// Common aliases
var $Reader = $protobuf.Reader, $Writer = $protobuf.Writer, $util = $protobuf.util;

// Exported root namespace
var $root = $protobuf.roots["default"] || ($protobuf.roots["default"] = {});

$root.hello_input = (function() {

    /**
     * Properties of a hello_input.
     * @exports Ihello_input
     * @interface Ihello_input
     * @property {string|null} [name] hello_input name
     */

    /**
     * Constructs a new hello_input.
     * @exports hello_input
     * @classdesc Represents a hello_input.
     * @implements Ihello_input
     * @constructor
     * @param {Ihello_input=} [properties] Properties to set
     */
    function hello_input(properties) {
        if (properties)
            for (var keys = Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null)
                    this[keys[i]] = properties[keys[i]];
    }

    /**
     * hello_input name.
     * @member {string} name
     * @memberof hello_input
     * @instance
     */
    hello_input.prototype.name = "";

    /**
     * Creates a new hello_input instance using the specified properties.
     * @function create
     * @memberof hello_input
     * @static
     * @param {Ihello_input=} [properties] Properties to set
     * @returns {hello_input} hello_input instance
     */
    hello_input.create = function create(properties) {
        return new hello_input(properties);
    };

    /**
     * Encodes the specified hello_input message. Does not implicitly {@link hello_input.verify|verify} messages.
     * @function encode
     * @memberof hello_input
     * @static
     * @param {Ihello_input} message hello_input message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    hello_input.encode = function encode(message, writer) {
        if (!writer)
            writer = $Writer.create();
        if (message.name != null && Object.hasOwnProperty.call(message, "name"))
            writer.uint32(/* id 1, wireType 2 =*/10).string(message.name);
        return writer;
    };

    /**
     * Encodes the specified hello_input message, length delimited. Does not implicitly {@link hello_input.verify|verify} messages.
     * @function encodeDelimited
     * @memberof hello_input
     * @static
     * @param {Ihello_input} message hello_input message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    hello_input.encodeDelimited = function encodeDelimited(message, writer) {
        return this.encode(message, writer).ldelim();
    };

    /**
     * Decodes a hello_input message from the specified reader or buffer.
     * @function decode
     * @memberof hello_input
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {hello_input} hello_input
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    hello_input.decode = function decode(reader, length, error) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        var end = length === undefined ? reader.len : reader.pos + length, message = new $root.hello_input();
        while (reader.pos < end) {
            var tag = reader.uint32();
            if (tag === error)
                break;
            switch (tag >>> 3) {
            case 1: {
                    message.name = reader.string();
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
     * Decodes a hello_input message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof hello_input
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {hello_input} hello_input
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    hello_input.decodeDelimited = function decodeDelimited(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a hello_input message.
     * @function verify
     * @memberof hello_input
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    hello_input.verify = function verify(message) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (message.name != null && message.hasOwnProperty("name"))
            if (!$util.isString(message.name))
                return "name: string expected";
        return null;
    };

    /**
     * Creates a hello_input message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof hello_input
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {hello_input} hello_input
     */
    hello_input.fromObject = function fromObject(object) {
        if (object instanceof $root.hello_input)
            return object;
        var message = new $root.hello_input();
        if (object.name != null)
            message.name = String(object.name);
        return message;
    };

    /**
     * Creates a plain object from a hello_input message. Also converts values to other types if specified.
     * @function toObject
     * @memberof hello_input
     * @static
     * @param {hello_input} message hello_input
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    hello_input.toObject = function toObject(message, options) {
        if (!options)
            options = {};
        var object = {};
        if (options.defaults)
            object.name = "";
        if (message.name != null && message.hasOwnProperty("name"))
            object.name = message.name;
        return object;
    };

    /**
     * Converts this hello_input to JSON.
     * @function toJSON
     * @memberof hello_input
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    hello_input.prototype.toJSON = function toJSON() {
        return this.constructor.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the default type url for hello_input
     * @function getTypeUrl
     * @memberof hello_input
     * @static
     * @param {string} [typeUrlPrefix] your custom typeUrlPrefix(default "type.googleapis.com")
     * @returns {string} The default type url
     */
    hello_input.getTypeUrl = function getTypeUrl(typeUrlPrefix) {
        if (typeUrlPrefix === undefined) {
            typeUrlPrefix = "type.googleapis.com";
        }
        return typeUrlPrefix + "/hello_input";
    };

    return hello_input;
})();

$root.hello_output = (function() {

    /**
     * Properties of a hello_output.
     * @exports Ihello_output
     * @interface Ihello_output
     * @property {number|null} [result] hello_output result
     */

    /**
     * Constructs a new hello_output.
     * @exports hello_output
     * @classdesc Represents a hello_output.
     * @implements Ihello_output
     * @constructor
     * @param {Ihello_output=} [properties] Properties to set
     */
    function hello_output(properties) {
        if (properties)
            for (var keys = Object.keys(properties), i = 0; i < keys.length; ++i)
                if (properties[keys[i]] != null)
                    this[keys[i]] = properties[keys[i]];
    }

    /**
     * hello_output result.
     * @member {number} result
     * @memberof hello_output
     * @instance
     */
    hello_output.prototype.result = 0;

    /**
     * Creates a new hello_output instance using the specified properties.
     * @function create
     * @memberof hello_output
     * @static
     * @param {Ihello_output=} [properties] Properties to set
     * @returns {hello_output} hello_output instance
     */
    hello_output.create = function create(properties) {
        return new hello_output(properties);
    };

    /**
     * Encodes the specified hello_output message. Does not implicitly {@link hello_output.verify|verify} messages.
     * @function encode
     * @memberof hello_output
     * @static
     * @param {Ihello_output} message hello_output message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    hello_output.encode = function encode(message, writer) {
        if (!writer)
            writer = $Writer.create();
        if (message.result != null && Object.hasOwnProperty.call(message, "result"))
            writer.uint32(/* id 1, wireType 0 =*/8).int32(message.result);
        return writer;
    };

    /**
     * Encodes the specified hello_output message, length delimited. Does not implicitly {@link hello_output.verify|verify} messages.
     * @function encodeDelimited
     * @memberof hello_output
     * @static
     * @param {Ihello_output} message hello_output message or plain object to encode
     * @param {$protobuf.Writer} [writer] Writer to encode to
     * @returns {$protobuf.Writer} Writer
     */
    hello_output.encodeDelimited = function encodeDelimited(message, writer) {
        return this.encode(message, writer).ldelim();
    };

    /**
     * Decodes a hello_output message from the specified reader or buffer.
     * @function decode
     * @memberof hello_output
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @param {number} [length] Message length if known beforehand
     * @returns {hello_output} hello_output
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    hello_output.decode = function decode(reader, length, error) {
        if (!(reader instanceof $Reader))
            reader = $Reader.create(reader);
        var end = length === undefined ? reader.len : reader.pos + length, message = new $root.hello_output();
        while (reader.pos < end) {
            var tag = reader.uint32();
            if (tag === error)
                break;
            switch (tag >>> 3) {
            case 1: {
                    message.result = reader.int32();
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
     * Decodes a hello_output message from the specified reader or buffer, length delimited.
     * @function decodeDelimited
     * @memberof hello_output
     * @static
     * @param {$protobuf.Reader|Uint8Array} reader Reader or buffer to decode from
     * @returns {hello_output} hello_output
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    hello_output.decodeDelimited = function decodeDelimited(reader) {
        if (!(reader instanceof $Reader))
            reader = new $Reader(reader);
        return this.decode(reader, reader.uint32());
    };

    /**
     * Verifies a hello_output message.
     * @function verify
     * @memberof hello_output
     * @static
     * @param {Object.<string,*>} message Plain object to verify
     * @returns {string|null} `null` if valid, otherwise the reason why it is not
     */
    hello_output.verify = function verify(message) {
        if (typeof message !== "object" || message === null)
            return "object expected";
        if (message.result != null && message.hasOwnProperty("result"))
            if (!$util.isInteger(message.result))
                return "result: integer expected";
        return null;
    };

    /**
     * Creates a hello_output message from a plain object. Also converts values to their respective internal types.
     * @function fromObject
     * @memberof hello_output
     * @static
     * @param {Object.<string,*>} object Plain object
     * @returns {hello_output} hello_output
     */
    hello_output.fromObject = function fromObject(object) {
        if (object instanceof $root.hello_output)
            return object;
        var message = new $root.hello_output();
        if (object.result != null)
            message.result = object.result | 0;
        return message;
    };

    /**
     * Creates a plain object from a hello_output message. Also converts values to other types if specified.
     * @function toObject
     * @memberof hello_output
     * @static
     * @param {hello_output} message hello_output
     * @param {$protobuf.IConversionOptions} [options] Conversion options
     * @returns {Object.<string,*>} Plain object
     */
    hello_output.toObject = function toObject(message, options) {
        if (!options)
            options = {};
        var object = {};
        if (options.defaults)
            object.result = 0;
        if (message.result != null && message.hasOwnProperty("result"))
            object.result = message.result;
        return object;
    };

    /**
     * Converts this hello_output to JSON.
     * @function toJSON
     * @memberof hello_output
     * @instance
     * @returns {Object.<string,*>} JSON object
     */
    hello_output.prototype.toJSON = function toJSON() {
        return this.constructor.toObject(this, $protobuf.util.toJSONOptions);
    };

    /**
     * Gets the default type url for hello_output
     * @function getTypeUrl
     * @memberof hello_output
     * @static
     * @param {string} [typeUrlPrefix] your custom typeUrlPrefix(default "type.googleapis.com")
     * @returns {string} The default type url
     */
    hello_output.getTypeUrl = function getTypeUrl(typeUrlPrefix) {
        if (typeUrlPrefix === undefined) {
            typeUrlPrefix = "type.googleapis.com";
        }
        return typeUrlPrefix + "/hello_output";
    };

    return hello_output;
})();

module.exports = $root;
