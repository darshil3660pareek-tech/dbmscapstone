// =====================================================================
// PROJECT 5 : University Cafeteria Food Demand & Waste Management System
// CO4 extension – MongoDB for semi-structured MENU METADATA (nutrition,
// allergens, regional variants, photos) and STUDENT FEEDBACK (free text,
// tags, optional photos) – data that explains *why* a dish is wasted.
//
// Run:   mongosh "mongodb://localhost:27017" nosql/mongo_menu_feedback.js
// Atlas: mongosh "mongodb+srv://<cluster>.mongodb.net/" --username <user> nosql/mongo_menu_feedback.js
//
// Relational vs document:
//  * Stock, recipes, preparation and waste need ACID + FKs (the mandatory
//    "insufficient stock => rollback" rule) -> PostgreSQL.
//  * Nutrition panels differ per dish, allergens are lists, feedback is
//    free text with optional ratings per aspect -> MongoDB documents.
// Link key: dish_code (UNIQUE in PostgreSQL).
// =====================================================================

db = db.getSiblingDB("cafeteria");
db.dish_metadata.drop();
db.feedback.drop();

db.createCollection("feedback", { validator: { $jsonSchema: {
  bsonType: "object", required: ["dish_code", "meal_date", "rating"],
  properties: { rating: { bsonType: "int", minimum: 1, maximum: 5 }, dish_code: { bsonType: "string" } } } } });

// ------------------------------------------------------------------ CREATE
db.dish_metadata.insertMany([
  { dish_code: "PANEERBM", name: "Paneer Butter Masala", cuisine: "North Indian",
    nutrition: { kcal: 410, protein_g: 16, fat_g: 29, carbs_g: 18 }, allergens: ["milk", "nuts"], spice_level: 2,
    photo: { uri: "s3://menu/paneerbm.jpg", w: 1200, h: 800 } },
  { dish_code: "LAUKI", name: "Lauki Chana Dal", cuisine: "North Indian",
    nutrition: { kcal: 160, protein_g: 7, fat_g: 5, carbs_g: 21, fibre_g: 6 }, allergens: [], spice_level: 1,
    variants: [ { region: "Punjabi", note: "with tadka" }, { region: "Gujarati", note: "slightly sweet" } ] },
  { dish_code: "CABBAGE", name: "Cabbage Poriyal", cuisine: "South Indian",
    nutrition: { kcal: 110, protein_g: 3, fat_g: 6, carbs_g: 11 }, allergens: ["mustard"], spice_level: 1 },
  { dish_code: "CHICKENCURRY", name: "Chicken Curry", cuisine: "North Indian",
    nutrition: { kcal: 380, protein_g: 28, fat_g: 24, carbs_g: 9 }, allergens: [], spice_level: 3, halal: true },
  { dish_code: "UPMA", name: "Rava Upma", cuisine: "South Indian",
    nutrition: { kcal: 250, protein_g: 6, fat_g: 9, carbs_g: 36 }, allergens: ["gluten"], spice_level: 1 },
  { dish_code: "GULAB", name: "Gulab Jamun", cuisine: "Indian sweet",
    nutrition: { kcal: 300, sugar_g: 38, fat_g: 12 }, allergens: ["milk", "gluten"], festive: true }
]);

const comments = {
  PANEERBM: ["Loved it!", "Best dish of the week", "Could be less oily"],
  LAUKI: ["Too watery", "Nobody likes lauki", "Bland, needs salt", "Ok"],
  CABBAGE: ["Overcooked", "Cold when served", "Fine"],
  CHICKENCURRY: ["Good but small portion", "Spicy and nice"],
  UPMA: ["Dry and lumpy", "Ran out of chutney"],
  GULAB: ["Perfect", "Too sweet"]
};
const base = { PANEERBM: 4.5, LAUKI: 2.1, CABBAGE: 2.6, CHICKENCURRY: 4.0, UPMA: 2.8, GULAB: 4.4 };
const fb = [];
let k = 0;
for (const [dish, avg] of Object.entries(base)) {
  for (let i = 0; i < 12; i++) {
    k++;
    const r = Math.max(1, Math.min(5, Math.round(avg + ((k * 37) % 5 - 2) * 0.5)));
    const doc = { dish_code: dish, meal_date: new Date(Date.now() - (i * 3 + 1) * 86400000), rating: NumberInt(r),
                  roll_no: "24BTC0" + (100 + (k % 140)), comment: comments[dish][k % comments[dish].length] };
    if (k % 4 === 0) doc.aspects = { taste: NumberInt(r), quantity: NumberInt(Math.min(5, r + 1)), temperature: NumberInt(Math.max(1, r - 1)) };
    if (k % 7 === 0) doc.photo = { uri: "s3://feedback/" + k + ".jpg" };
    fb.push(doc);
  }
}
db.feedback.insertMany(fb);

// ------------------------------------------------------------------ READ
print("--- Dishes that contain milk OR gluten (allergen array query)");
db.dish_metadata.find({ allergens: { $in: ["milk", "gluten"] } }, { _id: 0, dish_code: 1, allergens: 1 }).forEach(printjson);
print("--- High-protein dishes (>= 15 g) – query on a nested field");
db.dish_metadata.find({ "nutrition.protein_g": { $gte: 15 } }, { _id: 0, name: 1, "nutrition.protein_g": 1 }).forEach(printjson);

// ------------------------------------------------------------------ UPDATE / DELETE
db.dish_metadata.updateOne({ dish_code: "LAUKI" }, { $set: { status: "UNDER_REVIEW", review_reason: "high waste + low rating" } });
db.feedback.updateMany({ comment: /oily/i }, { $addToSet: { tags: "oil" } });
db.feedback.deleteMany({ comment: "" });

// ------------------------------------------------------------------ INDEXES
db.dish_metadata.createIndex({ dish_code: 1 }, { unique: true });
db.feedback.createIndex({ dish_code: 1, meal_date: -1 });
db.feedback.createIndex({ comment: "text" });                      // full-text search on comments

// ------------------------------------------------------------------ AGGREGATIONS
print("--- Average rating, number of reviews and share of 1-2 star reviews per dish");
db.feedback.aggregate([
  { $group: { _id: "$dish_code", avg_rating: { $avg: "$rating" }, reviews: { $sum: 1 },
              low: { $sum: { $cond: [{ $lte: ["$rating", 2] }, 1, 0] } } } },
  { $project: { avg_rating: { $round: ["$avg_rating", 2] }, reviews: 1, low_pct: { $round: [{ $multiply: [{ $divide: ["$low", "$reviews"] }, 100] }, 0] } } },
  { $sort: { avg_rating: 1 } }
]).forEach(printjson);

print("--- Text search: complaints about texture/temperature");
db.feedback.find({ $text: { $search: "watery overcooked cold lumpy dry" } }, { _id: 0, dish_code: 1, comment: 1 }).limit(6).forEach(printjson);

print("--- $lookup: low-rated dishes with their nutrition and allergens (candidates to re-design or drop)");
db.feedback.aggregate([
  { $group: { _id: "$dish_code", avg_rating: { $avg: "$rating" } } },
  { $match: { avg_rating: { $lt: 3 } } },
  { $lookup: { from: "dish_metadata", localField: "_id", foreignField: "dish_code", as: "meta" } },
  { $project: { _id: 0, dish: "$_id", avg_rating: { $round: ["$avg_rating", 2] }, kcal: { $first: "$meta.nutrition.kcal" }, status: { $first: "$meta.status" } } }
]).forEach(printjson);
// Combine with SQL v_dish_waste: LAUKI / CABBAGE / UPMA are also the highest-waste dishes in PostgreSQL.
