export interface Igs_info {
  version?: string | null;
}

export declare class gs_info implements Igs_info {
  constructor(properties?: Igs_info);
  version: string;
  static decode(reader: Uint8Array, length?: number): gs_info;
}

export interface Igs_capability {
  name?: string | null;
  features?: string | null;
  fields?: Record<string, string> | null;
}

export interface Igs_pad_info {
  name?: string | null;
  presence?: string | null;
  direction?: string | null;
  caps?: Igs_capability[] | null;
}

export interface Igs_option_info {
  name?: string | null;
  nick?: string | null;
  blurb?: string | null;
  typeName?: string | null;
  defaultValue?: string | null;
  enumValues?: string[] | null;
  intMin?: number | null;
  intMax?: number | null;
  doubleMin?: number | null;
  doubleMax?: number | null;
}

export interface Igs_element_info {
  longname?: string | null;
  name?: string | null;
  class?: string | null;
  iconName?: string | null;
  description?: string | null;
  documentationUri?: string | null;
  inputPads?: Igs_pad_info[] | null;
  outputPads?: Igs_pad_info[] | null;
  options?: Igs_option_info[] | null;
}

export declare class gs_element_info implements Igs_element_info {
  constructor(properties?: Igs_element_info);
  longname: string;
  name: string;
  class: string;
  iconName: string;
  description: string;
  documentationUri: string;
  inputPads: Igs_pad_info[];
  outputPads: Igs_pad_info[];
  options: Igs_option_info[];
}

export interface Igs_elements_info {
  elements?: Igs_element_info[] | null;
}

export declare class gs_elements_info implements Igs_elements_info {
  constructor(properties?: Igs_elements_info);
  elements: Igs_element_info[];
  static decode(reader: Uint8Array, length?: number): gs_elements_info;
}

export interface Igs_run_pipeline_request {
  pipeline?: string | null;
}

type WriterLike = {
  finish(): Uint8Array;
};

export declare class gs_run_pipeline_request implements Igs_run_pipeline_request {
  constructor(properties?: Igs_run_pipeline_request);
  pipeline: string;
  static create(properties?: Igs_run_pipeline_request): gs_run_pipeline_request;
  static encode(message: Igs_run_pipeline_request, writer?: WriterLike): WriterLike;
}

export interface Igs_pipeline_output {
  output?: string | null;
  exitCode?: number | null;
  error?: string | null;
}

export declare class gs_pipeline_output implements Igs_pipeline_output {
  constructor(properties?: Igs_pipeline_output);
  output: string;
  exitCode: number;
  error: string;
  static decode(reader: Uint8Array, length?: number): gs_pipeline_output;
}