type Keyed = { id: string; pinKey?: string };
export const pinKeyOf = (x: Keyed) => x.pinKey ?? x.id;
