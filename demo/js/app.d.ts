import * as $protobuf from "protobufjs";
import Long = require("long");
/** Properties of a hello_input. */
export interface Ihello_input {

    /** hello_input name */
    name?: (string|null);
}

/** Represents a hello_input. */
export class hello_input implements Ihello_input {

    /**
     * Constructs a new hello_input.
     * @param [properties] Properties to set
     */
    constructor(properties?: Ihello_input);

    /** hello_input name. */
    public name: string;

    /**
     * Creates a new hello_input instance using the specified properties.
     * @param [properties] Properties to set
     * @returns hello_input instance
     */
    public static create(properties?: Ihello_input): hello_input;

    /**
     * Encodes the specified hello_input message. Does not implicitly {@link hello_input.verify|verify} messages.
     * @param message hello_input message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    public static encode(message: Ihello_input, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Encodes the specified hello_input message, length delimited. Does not implicitly {@link hello_input.verify|verify} messages.
     * @param message hello_input message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    public static encodeDelimited(message: Ihello_input, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Decodes a hello_input message from the specified reader or buffer.
     * @param reader Reader or buffer to decode from
     * @param [length] Message length if known beforehand
     * @returns hello_input
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    public static decode(reader: ($protobuf.Reader|Uint8Array), length?: number): hello_input;

    /**
     * Decodes a hello_input message from the specified reader or buffer, length delimited.
     * @param reader Reader or buffer to decode from
     * @returns hello_input
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    public static decodeDelimited(reader: ($protobuf.Reader|Uint8Array)): hello_input;

    /**
     * Verifies a hello_input message.
     * @param message Plain object to verify
     * @returns `null` if valid, otherwise the reason why it is not
     */
    public static verify(message: { [k: string]: any }): (string|null);

    /**
     * Creates a hello_input message from a plain object. Also converts values to their respective internal types.
     * @param object Plain object
     * @returns hello_input
     */
    public static fromObject(object: { [k: string]: any }): hello_input;

    /**
     * Creates a plain object from a hello_input message. Also converts values to other types if specified.
     * @param message hello_input
     * @param [options] Conversion options
     * @returns Plain object
     */
    public static toObject(message: hello_input, options?: $protobuf.IConversionOptions): { [k: string]: any };

    /**
     * Converts this hello_input to JSON.
     * @returns JSON object
     */
    public toJSON(): { [k: string]: any };

    /**
     * Gets the default type url for hello_input
     * @param [typeUrlPrefix] your custom typeUrlPrefix(default "type.googleapis.com")
     * @returns The default type url
     */
    public static getTypeUrl(typeUrlPrefix?: string): string;
}

/** Properties of a hello_output. */
export interface Ihello_output {

    /** hello_output result */
    result?: (number|null);
}

/** Represents a hello_output. */
export class hello_output implements Ihello_output {

    /**
     * Constructs a new hello_output.
     * @param [properties] Properties to set
     */
    constructor(properties?: Ihello_output);

    /** hello_output result. */
    public result: number;

    /**
     * Creates a new hello_output instance using the specified properties.
     * @param [properties] Properties to set
     * @returns hello_output instance
     */
    public static create(properties?: Ihello_output): hello_output;

    /**
     * Encodes the specified hello_output message. Does not implicitly {@link hello_output.verify|verify} messages.
     * @param message hello_output message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    public static encode(message: Ihello_output, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Encodes the specified hello_output message, length delimited. Does not implicitly {@link hello_output.verify|verify} messages.
     * @param message hello_output message or plain object to encode
     * @param [writer] Writer to encode to
     * @returns Writer
     */
    public static encodeDelimited(message: Ihello_output, writer?: $protobuf.Writer): $protobuf.Writer;

    /**
     * Decodes a hello_output message from the specified reader or buffer.
     * @param reader Reader or buffer to decode from
     * @param [length] Message length if known beforehand
     * @returns hello_output
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    public static decode(reader: ($protobuf.Reader|Uint8Array), length?: number): hello_output;

    /**
     * Decodes a hello_output message from the specified reader or buffer, length delimited.
     * @param reader Reader or buffer to decode from
     * @returns hello_output
     * @throws {Error} If the payload is not a reader or valid buffer
     * @throws {$protobuf.util.ProtocolError} If required fields are missing
     */
    public static decodeDelimited(reader: ($protobuf.Reader|Uint8Array)): hello_output;

    /**
     * Verifies a hello_output message.
     * @param message Plain object to verify
     * @returns `null` if valid, otherwise the reason why it is not
     */
    public static verify(message: { [k: string]: any }): (string|null);

    /**
     * Creates a hello_output message from a plain object. Also converts values to their respective internal types.
     * @param object Plain object
     * @returns hello_output
     */
    public static fromObject(object: { [k: string]: any }): hello_output;

    /**
     * Creates a plain object from a hello_output message. Also converts values to other types if specified.
     * @param message hello_output
     * @param [options] Conversion options
     * @returns Plain object
     */
    public static toObject(message: hello_output, options?: $protobuf.IConversionOptions): { [k: string]: any };

    /**
     * Converts this hello_output to JSON.
     * @returns JSON object
     */
    public toJSON(): { [k: string]: any };

    /**
     * Gets the default type url for hello_output
     * @param [typeUrlPrefix] your custom typeUrlPrefix(default "type.googleapis.com")
     * @returns The default type url
     */
    public static getTypeUrl(typeUrlPrefix?: string): string;
}
